package com.vortx.android.mediaserver

import com.vortx.android.home.ExternalMetadataResolver
import com.vortx.android.home.ExternalSeed
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.network.NetworkSharePolicy
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import okhttp3.Call
import org.json.JSONArray
import org.json.JSONObject
import java.net.URLEncoder

/** Artwork lookup may enrich an admitted server item, never replace it with another title. */
internal fun admittedServerItems(seeds: List<ExternalSeed>, enriched: List<MetaItem>) =
    seeds.mapIndexed { index, seed ->
        enriched.getOrNull(index)?.takeIf { it.id == seed.imdb && it.type == seed.type }
            ?: MetaItem(id = seed.imdb, type = seed.type, name = seed.title, serverTitleOnly = true)
    }

internal const val MEDIA_SERVER_CATALOG_PREFIX = "vortx.home.mediaServers:"

internal data class MediaServerRailsRefresh(
    val rails: List<Catalog>,
    val changed: Boolean,
)

internal data class HomeServerBatch(
    val rails: List<Catalog>,
    val transientIds: Set<String> = emptySet(),
    val complete: Boolean = transientIds.isEmpty(),
) {
    companion object {
        fun combine(pages: List<HomeServerBatch>) = HomeServerBatch(
            pages.flatMap { it.rails },
            pages.flatMapTo(mutableSetOf()) { it.transientIds },
            pages.all { it.complete },
        )
    }
}

internal interface MediaServerCatalogSource {
    fun configurationGeneration(): Long?
    fun activeServerIds(expectedGeneration: Long): Set<String>
    fun posterRevision(): Long = 0
    suspend fun fetch(expectedGeneration: Long, viewer: PlaybackOwnerToken,
                      onTitles: (List<Catalog>) -> Unit = {}): Result<HomeServerBatch>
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
    private var posters = 0L
    private var viewer: PlaybackOwnerToken? = null
    private var lastSuccessAt: Long? = null
    private var cachedRails: List<Catalog> = emptyList()
    private var freshAt: Map<String, Long> = emptyMap()

    suspend fun refresh(onTitles: (List<Catalog>) -> Unit = {}): MediaServerRailsRefresh = refreshMutex.withLock {
        val captured = PlaybackOwnerEpoch.capture()
        val expected = source.configurationGeneration()
        val plan = synchronized(stateLock) {
            val visibleBefore = cachedRails
            if (expected == null || captured == null || !captured.isActive) {
                resetLocked(null)
                return MediaServerRailsRefresh(emptyList(), visibleBefore.isNotEmpty())
            }
            val lookup = source.posterRevision()
            if (generation != expected || viewer !== captured || posters != lookup) resetLocked(expected)
            posters = lookup
            viewer = captured
            cachedRails = visibleRails(cachedRails)
            val last = lastSuccessAt
            if (last != null && nowMillis() - last in 0L until REFRESH_INTERVAL_MS) {
                return MediaServerRailsRefresh(cachedRails, visibleBefore != cachedRails)
            }
            FetchPlan(expected, captured, visibleBefore, revision, cachedRails.isEmpty())
        }

        val result = source.fetch(plan.expectedGeneration, plan.viewer) { titles ->
            // Only a cold load needs placeholders. Never extend the age of existing server rows.
            if (plan.cold && titles.isNotEmpty()) {
                val preview = synchronized(stateLock) {
                    if (revision != plan.revision || !plan.viewer.isActive || posters != source.posterRevision() ||
                        source.configurationGeneration() != plan.expectedGeneration) return@synchronized null
                    cachedRails = admittedRails(titles, plan.expectedGeneration)
                    val now = nowMillis()
                    freshAt = cachedRails.associate { it.id to (freshAt[it.id] ?: now) }
                    cachedRails
                }
                if (preview != null) onTitles(preview)
            }
        }
        synchronized(stateLock) {
            if (revision != plan.revision) {
                return@synchronized MediaServerRailsRefresh(cachedRails, plan.visibleBefore != cachedRails)
            }
            revision++
            if (viewer?.isActive != true || posters != source.posterRevision() ||
                source.configurationGeneration() != plan.expectedGeneration ||
                result.isFailure) {
                resetLocked(null)
                return@synchronized MediaServerRailsRefresh(emptyList(), plan.visibleBefore.isNotEmpty())
            }
            val batch = result.getOrThrow()
            val now = nowMillis()
            // Only a transient failure on this exact server and type can borrow its old row.
            val freshIds = batch.rails.mapTo(hashSetOf()) { it.id }
            val retained = cachedRails.filter {
                it.id !in freshIds && it.id in batch.transientIds && withinGrace(it.id, now)
            }
            cachedRails = admittedRails(batch.rails + retained, plan.expectedGeneration)
            freshAt = cachedRails.associate { row ->
                row.id to if (row.id in freshIds) now else freshAt.getValue(row.id)
            }
            lastSuccessAt = if (batch.complete) now else null
            MediaServerRailsRefresh(cachedRails, plan.visibleBefore != cachedRails)
        }
    }

    // A denial can invalidate one server without changing another server's grant.
    // Check membership after enrichment, on cache reads and at Home publication.
    fun visibleRails(rows: List<Catalog>): List<Catalog> = synchronized(stateLock) {
        val expected = generation ?: return@synchronized emptyList()
        if (rows !== cachedRails || viewer?.isActive != true || rows.isEmpty() ||
            posters != source.posterRevision()) return@synchronized emptyList()
        val admitted = admittedRails(rows, expected)
        val now = nowMillis()
        if (admitted.all { withinGrace(it.id, now) }) admitted else admitted.filter { withinGrace(it.id, now) }
    }

    // At most one extra refresh interval. A retry never renews the age of another row.
    private fun withinGrace(id: String, now: Long): Boolean =
        freshAt[id]?.let { now - it in 0L until 2 * REFRESH_INTERVAL_MS } == true

    private fun admittedRails(rows: List<Catalog>, expected: Long): List<Catalog> {
        if (rows.isEmpty()) return rows
        val active = source.activeServerIds(expected)
        val allowed = rows.filter {
            it.id.startsWith(MEDIA_SERVER_CATALOG_PREFIX) &&
                it.id.removePrefix(MEDIA_SERVER_CATALOG_PREFIX).substringBefore(':') in active
        }
        return if (allowed.size == rows.size) rows else allowed
    }

    /** A refusal leaves other grants intact. Retire pending work and bypass the warm-cache timer. */
    fun configurationChanged(owner: PlaybackOwnerToken?): List<Catalog> = synchronized(stateLock) {
        val expected = generation
        if (owner == null || viewer !== owner || !owner.isActive || expected == null ||
            source.configurationGeneration() != expected) {
            resetLocked(null)
        } else {
            revision++
            lastSuccessAt = null
            cachedRails = visibleRails(cachedRails)
        }
        cachedRails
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
        freshAt = emptyMap()
    }

    private data class FetchPlan(
        val expectedGeneration: Long,
        val viewer: PlaybackOwnerToken,
        val visibleBefore: List<Catalog>,
        val revision: Long,
        val cold: Boolean,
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

/** Admission is per server. Another server's refusal must not invalidate this grant. */
internal class HomeServerGrant(
    val config: MediaServerConfig,
    private val generation: Long,
    private val viewer: PlaybackOwnerToken,
    private val activeViewer: () -> PlaybackOwnerToken? = { MediaServerRepository.viewer() },
    private val snapshot: () -> MediaServerRepository.CatalogSnapshot = { MediaServerRepository.catalogSnapshot() },
    private val report: (Int) -> Unit = { MediaServerRepository.refused(config.id, generation, viewer, it) },
) {
    fun current(): Boolean {
        if (!viewer.isActive || activeViewer() !== viewer) return false
        val live = snapshot()
        return live.generation == generation && config in live.configs && viewer.isActive
    }

    fun refused(status: Int) {
        if (current()) report(status)
    }

    fun http(calls: Call.Factory) = MediaServerHttp(calls, ::current, ::refused)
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

    override fun posterRevision() = MediaServerRepository.homePosters.value.revision

    override suspend fun fetch(expectedGeneration: Long, viewer: PlaybackOwnerToken,
                               onTitles: (List<Catalog>) -> Unit): Result<HomeServerBatch> = try {
        check(MediaServerRepository.viewer() === viewer)
        val snapshot = MediaServerRepository.catalogSnapshot()
        check(snapshot.generation == expectedGeneration && snapshot.configs.isNotEmpty()) {
            "Media-server configuration changed"
        }
        val lookup = MediaServerRepository.homePosters.value
        val serverResults = coroutineScope {
            val titles = List(snapshot.configs.size) { emptyList<Catalog>() }.toMutableList()
            snapshot.configs.mapIndexed { index, config ->
                async {
                    fetchServer(
                        HomeServerGrant(config, expectedGeneration, viewer),
                        postersAllowed = { lookup.enabled && MediaServerRepository.homePosters.value === lookup },
                        onTitles = { rows ->
                            synchronized(titles) {
                                titles[index] = rows
                                onTitles(titles.flatten())
                            }
                        },
                    )
                }
            }.awaitAll()
        }
        check(MediaServerRepository.viewer() === viewer && MediaServerRepository.catalogSnapshot().generation == expectedGeneration) {
            "Media-server configuration changed"
        }
        Result.success(HomeServerBatch.combine(serverResults))
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Throwable) {
        Result.failure(error)
    }

    internal suspend fun fetchServer(
        grant: HomeServerGrant,
        calls: Call.Factory = MediaServerHttp.client,
        postersAllowed: () -> Boolean = { true },
        onTitles: (List<Catalog>) -> Unit = {},
        enrich: suspend (List<ExternalSeed>, () -> Boolean) -> List<MetaItem> = { seeds, current ->
            ExternalMetadataResolver.resolveServer(seeds, current)
        },
    ): HomeServerBatch = coroutineScope {
        val config = grant.config
        val http = grant.http(calls)
        if (config.kind != MediaServerKind.PLEX && invalidUser(config)) {
            grant.refused(401)
            return@coroutineScope HomeServerBatch(emptyList(), complete = false)
        }
        val results = listOf(MediaType.MOVIE, MediaType.SERIES).map { type ->
            async {
                type to when (config.kind) {
                    MediaServerKind.PLEX -> fetchPlex(config, type, http)
                    MediaServerKind.JELLYFIN, MediaServerKind.EMBY -> fetchJellyfin(config, type, http)
                }
            }
        }.awaitAll()
        val failures = results.mapNotNull { it.second.exceptionOrNull() }
        if (MediaServerProviderException.AuthFailed in failures || MediaServerProviderException.Denied in failures)
            return@coroutineScope HomeServerBatch(emptyList(), complete = false)
        val rows = mutableListOf<Pair<String, List<ExternalSeed>>>()
        val transientIds = mutableSetOf<String>()
        for ((type, result) in results) {
            val id = "$MEDIA_SERVER_CATALOG_PREFIX${config.id}:${type.id}"
            if (result.exceptionOrNull() is TransientFailure) transientIds += id
            val seeds = result.getOrNull()?.takeIf { it.isNotEmpty() } ?: continue
            rows += id to seeds.distinctBy(ExternalSeed::imdb).take(MAX_ITEMS)
        }
        fun current() = grant.current() && postersAllowed()
        fun row(id: String, seeds: List<ExternalSeed>, art: List<MetaItem> = emptyList()) =
            Catalog(id = id, title = "Recently added on ${config.displayName}", items = admittedServerItems(seeds, art))
        if (!grant.current()) return@coroutineScope HomeServerBatch(emptyList(), complete = false)
        val titles = rows.map { (id, seeds) -> row(id, seeds) }
        if (titles.isNotEmpty()) onTitles(titles)
        val resolved = mutableListOf<Catalog>()
        for ((id, seeds) in rows) {
            if (!current()) break
            resolved += row(id, seeds, enrich(seeds, ::current))
        }
        if (!grant.current()) return@coroutineScope HomeServerBatch(emptyList(), complete = false)
        val rails = if (current()) resolved else titles
        HomeServerBatch(rails, transientIds, complete = failures.isEmpty())
    }

    private fun invalidUser(config: MediaServerConfig) =
        config.userId.isBlank() || config.userId == "." || config.userId == ".."

    internal suspend fun fetchJellyfin(
        config: MediaServerConfig,
        type: MediaType,
        http: MediaServerHttp = MediaServerHttp(),
    ): Result<List<ExternalSeed>> = requestResult {
        val base = MediaServerResolve.normalizedBase(config.baseUrl) ?: error("Invalid media-server URL")
        val include = if (type == MediaType.MOVIE) "Movie" else "Series"
        if (invalidUser(config))
            throw MediaServerProviderException.AuthFailed
        val user = encode(config.userId)
        val fields = "IncludeItemTypes=$include&Fields=ProviderIds&Limit=$MAX_ITEMS"
        suspend fun legacy() = http.request(
            method = "GET",
            urlString = "$base/Users/$user/Items/Latest?$fields",
            headers = config.accessHeaders(),
        )
        val response = if (config.kind == MediaServerKind.JELLYFIN) {
            val latest = http.request(
                method = "GET",
                urlString = "$base/Items/Latest?userId=$user&$fields",
                headers = config.accessHeaders(),
            )
            // A fresh request checks the same Home grant again, even on an older server.
            if (latest.status == 404 || latest.status == 405) legacy() else latest
        } else legacy()
        requireServerAccess(response.status)
        if (response.status == 404 || response.status == 405) throw MediaServerProviderException.Unsupported
        if (transient(response.status)) throw TransientFailure()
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
                if (config.apiKey.isNotEmpty() && imdb.contains(config.apiKey)) continue
                add(ExternalSeed(imdb, type, serverTitle(item.opt("Name"), config.apiKey) ?: imdb))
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
        var onlyTransient = bases.isNotEmpty()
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
            if (!response.isSuccess) {
                if (!transient(lastStatus)) onlyTransient = false
                continue
            }
            val metadata = JSONObject(response.body)
                .getJSONObject("MediaContainer").let {
                    it.optJSONArray("Metadata") ?: if (it.opt("size") == 0) JSONArray() else error("Invalid Plex response")
                }
            return@requestResult buildList {
                for (index in 0 until metadata.length()) {
                    val item = metadata.optJSONObject(index) ?: continue
                    if (item.opt("type") != expected) continue
                    val imdb = plexImdb(item) ?: continue
                    if (config.apiKey.isNotEmpty() && imdb.contains(config.apiKey)) continue
                    add(ExternalSeed(imdb, type, serverTitle(item.opt("title"), config.apiKey) ?: imdb))
                    if (size == MAX_ITEMS) break
                }
            }
        }
        if (onlyTransient) throw TransientFailure()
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
        value.length in 3..14 && value.startsWith("tt") && value.drop(2).all { it in '0'..'9' }

    private fun serverTitle(raw: Any?, token: String): String? = (raw as? String)?.trim()?.takeIf { title ->
        title.length in 1..192 && title.none { it.isISOControl() || it == '/' || it == '\\' } &&
            (token.isEmpty() || !title.contains(token, ignoreCase = true)) &&
            !NetworkSharePolicy.isVideo(title.substringBefore('?').substringBefore('#').trimEnd()) &&
            !privateLabel.containsMatchIn(title)
    }

    private val privateLabel = Regex(
        """\.strm\s*($|[?#])|[?&#][^ ]*=|%2f|%5c|(?:token|api[_-]?key|authorization)\s*[:=]|secret\s*=|^secret\s*:""",
        RegexOption.IGNORE_CASE,
    )

    private class TransientFailure : Exception()
    private fun transient(status: Int) = status == MediaServerHttp.HOME_NETWORK_FAILURE || status == 408 || status in 500..599
    private const val MAX_ITEMS = 20
}
