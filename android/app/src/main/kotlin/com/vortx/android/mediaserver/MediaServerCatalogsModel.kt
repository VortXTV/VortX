package com.vortx.android.mediaserver

import com.vortx.android.home.ExternalMetadataResolver
import com.vortx.android.home.ExternalSeed
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder

/** Artwork lookup may enrich an admitted server item, never replace it with another title. */
internal fun admittedServerItems(seeds: List<ExternalSeed>, enriched: List<MetaItem>) =
    seeds.mapIndexed { index, seed ->
        enriched.getOrNull(index)?.takeIf { it.id == seed.imdb && it.type == seed.type }
            ?: MetaItem(id = seed.imdb, type = seed.type, name = seed.title)
    }

internal const val MEDIA_SERVER_CATALOG_PREFIX = "vortx.home.mediaServers:"

internal data class MediaServerRailsRefresh(
    val rails: List<Catalog>,
    val changed: Boolean,
)

internal interface MediaServerCatalogSource {
    fun configurationGeneration(): Long?
    fun activeServerIds(expectedGeneration: Long): Set<String>
    suspend fun fetch(expectedGeneration: Long): Result<List<Catalog>>
}

/** Cached, generation-fenced Home rails from the currently connected Plex/Jellyfin/Emby servers. */
internal class MediaServerCatalogsModel(
    private val source: MediaServerCatalogSource = RepositoryMediaServerCatalogSource,
    private val nowMillis: () -> Long = System::currentTimeMillis,
) {
    private val refreshMutex = Mutex()
    private val stateLock = Any()
    private var revision = 0L
    private var generation: Long? = null
    private var viewer: PlaybackOwnerToken? = null
    private var lastSuccessAt: Long? = null
    private var cachedRails: List<Catalog> = emptyList()

    suspend fun refresh(): MediaServerRailsRefresh = refreshMutex.withLock {
        val captured = PlaybackOwnerEpoch.capture()
        val expected = source.configurationGeneration()
        val plan = synchronized(stateLock) {
            val visibleBefore = cachedRails
            if (expected == null || captured == null || !captured.isActive) {
                resetLocked(null)
                return MediaServerRailsRefresh(emptyList(), visibleBefore.isNotEmpty())
            }
            if (generation != expected || viewer !== captured) resetLocked(expected)
            viewer = captured
            cachedRails = visibleRails(cachedRails)
            val last = lastSuccessAt
            if (last != null && nowMillis() - last < REFRESH_INTERVAL_MS) {
                return MediaServerRailsRefresh(cachedRails, visibleBefore != cachedRails)
            }
            FetchPlan(expected, visibleBefore, revision)
        }

        val result = source.fetch(plan.expectedGeneration)
        synchronized(stateLock) {
            if (revision != plan.revision) {
                return@synchronized MediaServerRailsRefresh(cachedRails, plan.visibleBefore != cachedRails)
            }
            if (viewer?.isActive != true || source.configurationGeneration() != plan.expectedGeneration ||
                result.exceptionOrNull() is MediaServerProviderException.AuthFailed ||
                result.exceptionOrNull() is MediaServerProviderException.Denied) {
                resetLocked(null)
                return@synchronized MediaServerRailsRefresh(emptyList(), plan.visibleBefore.isNotEmpty())
            }
            result.onSuccess { rails ->
                cachedRails = admittedRails(rails, plan.expectedGeneration)
                lastSuccessAt = nowMillis()
            }
            cachedRails = visibleRails(cachedRails)
            MediaServerRailsRefresh(cachedRails, plan.visibleBefore != cachedRails)
        }
    }

    // A denial can invalidate one server without changing another server's grant.
    // Check membership after enrichment, on cache reads and at Home publication.
    fun visibleRails(rows: List<Catalog>): List<Catalog> = synchronized(stateLock) {
        val expected = generation ?: return@synchronized emptyList()
        if (rows !== cachedRails || viewer?.isActive != true || rows.isEmpty()) return@synchronized emptyList()
        admittedRails(rows, expected)
    }

    private fun admittedRails(rows: List<Catalog>, expected: Long): List<Catalog> {
        if (rows.isEmpty()) return rows
        val active = source.activeServerIds(expected)
        val allowed = rows.filter {
            it.id.startsWith(MEDIA_SERVER_CATALOG_PREFIX) &&
                it.id.removePrefix(MEDIA_SERVER_CATALOG_PREFIX).substringBefore(':') in active
        }
        return if (allowed.size == rows.size) rows else allowed
    }

    fun clear(): MediaServerRailsRefresh = synchronized(stateLock) {
        val hadRows = cachedRails.isNotEmpty()
        resetLocked(null)
        MediaServerRailsRefresh(emptyList(), hadRows)
    }

    private fun resetLocked(nextGeneration: Long?) {
        revision += 1L
        generation = nextGeneration
        viewer = null
        lastSuccessAt = null
        cachedRails = emptyList()
    }

    private data class FetchPlan(
        val expectedGeneration: Long,
        val visibleBefore: List<Catalog>,
        val revision: Long,
    )

    private companion object {
        const val REFRESH_INTERVAL_MS = 30 * 60 * 1000L
    }
}

internal fun withMediaServerRails(rows: List<Catalog>, rails: List<Catalog>): List<Catalog> {
    val base = rows.filterNot { it.id.startsWith(MEDIA_SERVER_CATALOG_PREFIX) }
    if (rails.isEmpty()) return base
    val anchor = base.indexOfFirst { it.id == "vortx.home.simklWatchlist" }
        .takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == "vortx.home.traktWatchlist" }.takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == "vortx.home.becauseYouWatched" }.takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == "vortx.home.topPicks" }.takeIf { it >= 0 }
        ?: -1
    return base.toMutableList().apply { addAll(anchor + 1, rails.filter { it.items.isNotEmpty() }) }
}

internal object RepositoryMediaServerCatalogSource : MediaServerCatalogSource {
    override fun configurationGeneration(): Long? =
        MediaServerRepository.viewer()?.let {
            MediaServerRepository.catalogSnapshot().takeIf { it.configs.isNotEmpty() }?.generation
        }

    override fun activeServerIds(expectedGeneration: Long): Set<String> {
        val snapshot = MediaServerRepository.catalogSnapshot()
        if (snapshot.generation != expectedGeneration) return emptySet()
        return snapshot.configs.mapTo(hashSetOf()) { it.id.toString() }
    }

    override suspend fun fetch(expectedGeneration: Long): Result<List<Catalog>> = try {
        val viewer = checkNotNull(MediaServerRepository.viewer())
        val snapshot = MediaServerRepository.catalogSnapshot()
        check(snapshot.generation == expectedGeneration && snapshot.configs.isNotEmpty()) {
            "Media-server configuration changed"
        }
        val serverResults = coroutineScope {
            snapshot.configs.map { config -> async { fetchServer(config, expectedGeneration, viewer) } }.awaitAll()
        }
        check(MediaServerRepository.viewer() === viewer && MediaServerRepository.catalogSnapshot().generation == expectedGeneration) {
            "Media-server configuration changed"
        }
        if (serverResults.none(ServerFetch::answered)) {
            if (serverResults.any(ServerFetch::denied)) throw MediaServerProviderException.Denied
            error("No media server answered")
        }
        Result.success(serverResults.flatMap(ServerFetch::rails))
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Throwable) {
        Result.failure(error)
    }

    private suspend fun fetchServer(config: MediaServerConfig, generation: Long, viewer: PlaybackOwnerToken): ServerFetch = coroutineScope {
        val movieWork = async { fetchType(config, MediaType.MOVIE) }
        val seriesWork = async { fetchType(config, MediaType.SERIES) }
        val movie = movieWork.await()
        val series = seriesWork.await()
        val failures = listOf(movie.exceptionOrNull(), series.exceptionOrNull())
        val refusal = when {
            MediaServerProviderException.AuthFailed in failures -> 401
            MediaServerProviderException.Denied in failures -> 403
            else -> null
        }
        if (refusal != null) MediaServerRepository.refused(config.id, generation, viewer, refusal)
        if (refusal != null || !viewer.isActive || config !in MediaServerRepository.catalogSnapshot().configs)
            return@coroutineScope ServerFetch(false, emptyList(), denied = true)
        val rails = buildList {
            movie.getOrNull()?.takeIf(List<ExternalSeed>::isNotEmpty)?.let { seeds ->
                add(catalog(config, MediaType.MOVIE, seeds))
            }
            series.getOrNull()?.takeIf(List<ExternalSeed>::isNotEmpty)?.let { seeds ->
                add(catalog(config, MediaType.SERIES, seeds))
            }
        }
        if (!viewer.isActive || config !in MediaServerRepository.catalogSnapshot().configs)
            return@coroutineScope ServerFetch(false, emptyList(), denied = true)
        ServerFetch(answered = movie.isSuccess || series.isSuccess, rails = rails)
    }

    private suspend fun catalog(
        config: MediaServerConfig,
        type: MediaType,
        seeds: List<ExternalSeed>,
    ): Catalog {
        val admitted = seeds.distinctBy(ExternalSeed::imdb).take(MAX_ITEMS)
        val resolved = admittedServerItems(admitted, ExternalMetadataResolver.resolve(admitted))
        return Catalog(
            id = "$MEDIA_SERVER_CATALOG_PREFIX${config.id}:${type.id}",
            title = "Recently added on ${config.displayName}",
            items = resolved,
        )
    }

    private suspend fun fetchType(config: MediaServerConfig, type: MediaType): Result<List<ExternalSeed>> =
        when (config.kind) {
            MediaServerKind.PLEX -> fetchPlex(config, type)
            MediaServerKind.JELLYFIN, MediaServerKind.EMBY -> fetchJellyfin(config, type)
        }

    internal suspend fun fetchJellyfin(
        config: MediaServerConfig,
        type: MediaType,
        http: MediaServerHttp = MediaServerHttp(),
    ): Result<List<ExternalSeed>> = requestResult {
        val base = MediaServerResolve.normalizedBase(config.baseUrl) ?: error("Invalid media-server URL")
        val include = if (type == MediaType.MOVIE) "Movie" else "Series"
        if (config.userId.isBlank() || config.userId == "." || config.userId == "..")
            throw MediaServerProviderException.AuthFailed
        val user = encode(config.userId)
        val response = http.request(
            method = "GET",
            urlString = "$base/Users/$user/Items/Latest?IncludeItemTypes=$include&Fields=ProviderIds&Limit=$MAX_ITEMS",
            headers = config.accessHeaders(),
        )
        requireServerAccess(response.status)
        check(response.isSuccess) { "Media server HTTP ${response.status}" }
        val raw = response.body.trim()
        val array = if (raw.startsWith("[")) JSONArray(raw) else JSONObject(raw).getJSONArray("Items")
        buildList {
            for (index in 0 until array.length()) {
                val item = array.optJSONObject(index) ?: continue
                if (item.opt("Type") != include) continue
                val imdb = item.optJSONObject("ProviderIds")?.keys()?.asSequence()
                    ?.firstOrNull { it.equals("imdb", ignoreCase = true) }
                    ?.let { item.optJSONObject("ProviderIds")?.optString(it) }
                    ?.takeIf(::isImdb) ?: continue
                add(ExternalSeed(imdb, type, item.optString("Name").takeIf(String::isNotBlank) ?: imdb))
                if (size == MAX_ITEMS) break
            }
        }
    }

    internal suspend fun fetchPlex(
        config: MediaServerConfig,
        type: MediaType,
        http: MediaServerHttp = MediaServerHttp(),
        clientId: String? = null,
    ): Result<List<ExternalSeed>> = requestResult {
        val kind = if (type == MediaType.MOVIE) "1" else "2"
        val expected = if (type == MediaType.MOVIE) "movie" else "show"
        val bases = config.urls.ifEmpty { listOf(config.baseUrl) }
            .mapNotNull(MediaServerResolve::normalizedBase)
        var lastStatus = 0
        for (base in bases) {
            val response = http.request(
                method = "GET",
                urlString = "$base/library/recentlyAdded?type=$kind&includeGuids=1",
                headers = mapOf(
                    "X-Plex-Token" to config.apiKey,
                    "X-Plex-Product" to PlexClient.PRODUCT,
                    "X-Plex-Client-Identifier" to (clientId ?: MediaServerRepository.plexClientId),
                    "Accept" to "application/json",
                ),
            )
            lastStatus = response.status
            requireServerAccess(lastStatus)
            if (!response.isSuccess) continue
            val metadata = JSONObject(response.body)
                .getJSONObject("MediaContainer").let {
                    it.optJSONArray("Metadata") ?: if (it.opt("size") == 0) JSONArray() else error("Invalid Plex response")
                }
            return@requestResult buildList {
                for (index in 0 until metadata.length()) {
                    val item = metadata.optJSONObject(index) ?: continue
                    if (item.opt("type") != expected) continue
                    val imdb = plexImdb(item) ?: continue
                    add(ExternalSeed(imdb, type, item.optString("title").takeIf(String::isNotBlank) ?: imdb))
                    if (size == MAX_ITEMS) break
                }
            }
        }
        error("Plex HTTP $lastStatus")
    }

    private fun plexImdb(item: JSONObject): String? {
        item.optString("guid").substringAfter("imdb://", "").takeIf(::isImdb)?.let { return it }
        val guids = item.optJSONArray("Guid") ?: return null
        for (index in 0 until guids.length()) {
            val id = guids.optJSONObject(index)?.optString("id").orEmpty()
                .substringAfter("imdb://", "")
            if (isImdb(id)) return id
        }
        return null
    }

    private suspend fun <T> requestResult(block: suspend () -> T): Result<T> = try {
        Result.success(block())
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Throwable) {
        Result.failure(error)
    }

    private fun encode(value: String): String = URLEncoder.encode(value, "UTF-8")
    private fun isImdb(value: String): Boolean =
        value.startsWith("tt") && value.length > 2 && value.drop(2).all(Char::isDigit)

    private data class ServerFetch(val answered: Boolean, val rails: List<Catalog>, val denied: Boolean = false)
    private const val MAX_ITEMS = 20
}
