package com.vortx.android.home

import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody
import okio.Buffer
import org.json.JSONObject
import java.io.IOException
import java.time.Instant
import java.time.ZoneId
import java.util.concurrent.CancellationException
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume

internal const val UPCOMING_EPISODES_CATALOG_ID = "vortx.home.upcomingEpisodes"
internal const val UPCOMING_MOVIES_CATALOG_ID = "vortx.home.upcomingMovies"

internal data class ReleaseCalendarOwner(
    val profileId: String,
    val generation: Long,
)

internal enum class ReleaseCalendarRailOutcome {
    UNCHANGED,
    UPDATED,
    INVALIDATED,
    RETAINED_AFTER_TRANSIENT_FAILURE,
    PARTIAL_AFTER_TRANSIENT_FAILURE,
    STALE_OWNER_IGNORED,
}

internal data class ReleaseCalendarRefresh(
    val episodes: List<MetaItem>,
    val movies: List<MetaItem>,
    val episodesChanged: Boolean,
    val moviesChanged: Boolean,
    val episodeOutcome: ReleaseCalendarRailOutcome,
    val movieOutcome: ReleaseCalendarRailOutcome,
    val events: List<ReleaseEvent>,
) {
    val changed: Boolean get() = episodesChanged || moviesChanged
}

internal sealed interface UpcomingMetaResponse {
    data class Success(val payload: JSONObject?) : UpcomingMetaResponse
    object TransientFailure : UpcomingMetaResponse
}

internal fun interface UpcomingMetaFetcher {
    suspend fun fetch(base: String, type: MediaType, id: String): UpcomingMetaResponse
}

/** Builds the two 45-day release rails from profile-local library and watchlist seeds. */
internal class ReleaseCalendarModel(
    private val fetcher: UpcomingMetaFetcher = HttpUpcomingMetaFetcher,
) {
    private var activeOwner: ReleaseCalendarOwner? = null
    private val episodeState = RailState()
    private val movieState = RailState()
    private var requestNumber = 0L
    private val fetchSlots = Semaphore(MAX_CONCURRENT_FETCHES)

    /**
     * Move the model to [owner] before any repository reads begin. A monotonically newer generation clears
     * both rails synchronously, so a failed profile-B refresh can never expose or restore profile-A data.
     * A late refresh from an older generation is rejected instead of moving ownership backwards.
     */
    fun activate(owner: ReleaseCalendarOwner): ReleaseCalendarRefresh {
        val current = activeOwner
        if (current == owner) return snapshot()
        if (current != null && owner.generation <= current.generation) {
            return snapshot(
                episodeOutcome = ReleaseCalendarRailOutcome.STALE_OWNER_IGNORED,
                movieOutcome = ReleaseCalendarRailOutcome.STALE_OWNER_IGNORED,
            )
        }
        activeOwner = owner
        val episodesChanged = episodeState.items.isNotEmpty()
        val moviesChanged = movieState.items.isNotEmpty()
        episodeState.clear()
        movieState.clear()
        return snapshot(
            episodesChanged = episodesChanged,
            moviesChanged = moviesChanged,
            episodeOutcome = ReleaseCalendarRailOutcome.INVALIDATED,
            movieOutcome = ReleaseCalendarRailOutcome.INVALIDATED,
        )
    }

    suspend fun refresh(
        owner: ReleaseCalendarOwner,
        library: List<MetaItem>,
        watchlist: List<MetaItem>,
        metaBases: List<String>,
        reference: Instant = Instant.now(),
        providers: Map<String, ReleaseProvider> = emptyMap(),
        zone: ZoneId = ZoneId.systemDefault(),
        onInvalidated: (ReleaseCalendarRefresh) -> Unit = {},
    ): ReleaseCalendarRefresh {
        val activated = activate(owner)
        if (activated.episodeOutcome == ReleaseCalendarRailOutcome.STALE_OWNER_IGNORED) return activated
        val request = ++requestNumber
        if (activated.changed) onInvalidated(activated)

        val seeds = (library + watchlist)
            .asSequence()
            .filter { !it.liveEvidence && !it.serverTitleOnly && !it.inferredEditorialType &&
                (it.id.startsWith("tt") || it.id.startsWith("tmdb:")) }
            .distinctBy { "${it.type.id}:${it.id}" }
            .toList()
        val series = seeds.filter { it.type == MediaType.SERIES }.take(MAX_TITLES)
        val movies = seeds.filter { it.type == MediaType.MOVIE }.take(MAX_TITLES)
        val bases = metaBases.map(String::trim).filter(String::isNotEmpty).distinct()

        val sources = bases.map { it to providers[it] }
        val episodeOwnerSeed = OwnerSeed(owner, series.map { it.id }, sources)
        val movieOwnerSeed = OwnerSeed(owner, movies.map { it.id }, sources)
        val episodeInvalidated = episodeState.prepare(episodeOwnerSeed)
        val movieInvalidated = movieState.prepare(movieOwnerSeed)
        if (episodeInvalidated || movieInvalidated) {
            onInvalidated(
                snapshot(
                    episodesChanged = episodeInvalidated,
                    moviesChanged = movieInvalidated,
                    episodeOutcome = if (episodeInvalidated) {
                        ReleaseCalendarRailOutcome.INVALIDATED
                    } else {
                        ReleaseCalendarRailOutcome.UNCHANGED
                    },
                    movieOutcome = if (movieInvalidated) {
                        ReleaseCalendarRailOutcome.INVALIDATED
                    } else {
                        ReleaseCalendarRailOutcome.UNCHANGED
                    },
                ),
            )
        }

        val episodeSignature = "${reference.atZone(zone).toLocalDate()}|$zone"
        val movieSignature = episodeSignature
        val fetchEpisodes = episodeState.completedSignature != episodeSignature
        val fetchMovies = movieState.completedSignature != movieSignature
        if (!fetchEpisodes && !fetchMovies) return snapshot()

        val (builtEpisodes, builtMovies) = coroutineScope {
            val episodeWork = if (fetchEpisodes) async {
                buildRail(series, bases, providers, reference, zone)
            } else {
                null
            }
            val movieWork = if (fetchMovies) async {
                buildRail(movies, bases, providers, reference, zone)
            } else {
                null
            }
            episodeWork?.await() to movieWork?.await()
        }

        // Another Home refresh can supersede this one while the add-on requests are in flight. Both the
        // monotonic owner and the per-rail seed key must still match before either result may publish.
        if (request != requestNumber || activeOwner != owner || episodeState.ownerSeed != episodeOwnerSeed ||
            movieState.ownerSeed != movieOwnerSeed) {
            return snapshot(
                episodeOutcome = ReleaseCalendarRailOutcome.STALE_OWNER_IGNORED,
                movieOutcome = ReleaseCalendarRailOutcome.STALE_OWNER_IGNORED,
            )
        }

        val episodeResult = builtEpisodes?.let { episodeState.applyBuild(episodeSignature, it) }
        val movieResult = builtMovies?.let { movieState.applyBuild(movieSignature, it) }
        return snapshot(
            episodesChanged = episodeResult?.changed == true,
            moviesChanged = movieResult?.changed == true,
            episodeOutcome = episodeResult?.outcome ?: ReleaseCalendarRailOutcome.UNCHANGED,
            movieOutcome = movieResult?.outcome ?: ReleaseCalendarRailOutcome.UNCHANGED,
        )
    }

    private suspend fun buildRail(
        seeds: List<MetaItem>, bases: List<String>, providers: Map<String, ReleaseProvider>,
        reference: Instant, zone: ZoneId,
    ): RailBuild {
        val outcomes = coroutineScope {
            seeds.map { seed -> async {
                fetchSlots.withPermit {
                    when (val lookup = firstMeta(seed.id, seed.type, bases)) {
                        is MetaLookup.Found -> withContext(Dispatchers.Default) {
                            releaseEvents(seed, lookup.meta, providers[lookup.base], reference, zone)
                        }
                        MetaLookup.Missing -> emptyList()
                        MetaLookup.TransientFailure -> null
                    }
                }
            } }.awaitAll()
        }
        val failed = seeds.indices.filter { outcomes[it] == null }.mapTo(hashSetOf()) { seeds[it].id }
        return RailBuild(outcomes.filterNotNull().flatten(), failed, reference, zone)
    }

    private suspend fun firstMeta(id: String, type: MediaType, bases: List<String>): MetaLookup {
        var sawTransientFailure = false
        for (base in bases) {
            val response = try {
                fetcher.fetch(base, type, id)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                UpcomingMetaResponse.TransientFailure
            }
            when (response) {
                is UpcomingMetaResponse.Success -> {
                    val payload = response.payload ?: continue
                    if (!payload.releaseAllowed(onDemand = true)) return MetaLookup.Missing
                    val meta = payload.optJSONObject("meta") ?: continue
                    if (withContext(Dispatchers.Default) { meta.releaseTitleAllowed(type, id) })
                        return MetaLookup.Found(meta, base)
                    if (meta.opt("id") == id) return MetaLookup.Missing
                }
                UpcomingMetaResponse.TransientFailure -> sawTransientFailure = true
            }
        }
        return if (sawTransientFailure) MetaLookup.TransientFailure else MetaLookup.Missing
    }

    private fun snapshot(
        episodesChanged: Boolean = false,
        moviesChanged: Boolean = false,
        episodeOutcome: ReleaseCalendarRailOutcome = ReleaseCalendarRailOutcome.UNCHANGED,
        movieOutcome: ReleaseCalendarRailOutcome = ReleaseCalendarRailOutcome.UNCHANGED,
    ) = ReleaseCalendarRefresh(
        episodes = episodeState.items,
        movies = movieState.items,
        episodesChanged = episodesChanged,
        moviesChanged = moviesChanged,
        episodeOutcome = episodeOutcome,
        movieOutcome = movieOutcome,
        events = episodeState.events + movieState.events,
    )

    private data class OwnerSeed(
        val owner: ReleaseCalendarOwner, val seedIds: List<String>, val sources: List<Pair<String, ReleaseProvider?>>,
    )

    private class RailState {
        var ownerSeed: OwnerSeed? = null
        var completedSignature: String? = null
        var items: List<MetaItem> = emptyList()
        var events: List<ReleaseEvent> = emptyList()

        fun clear() {
            ownerSeed = null
            completedSignature = null
            items = emptyList()
            events = emptyList()
        }

        fun prepare(nextOwnerSeed: OwnerSeed): Boolean {
            if (ownerSeed == nextOwnerSeed) return false
            val changed = items.isNotEmpty() || events.isNotEmpty()
            ownerSeed = nextOwnerSeed
            completedSignature = null
            items = emptyList()
            events = emptyList()
            return changed
        }

        fun applyBuild(signature: String, build: RailBuild): RailApply {
            val previous = items
            // A failed title can keep its own dates as a read-only hint. A separate title's
            // withdrawal, correction or honest empty response must always replace its older rows.
            val today = build.reference.atZone(build.zone).toLocalDate()
            val retained = events.filter { it.item.id in build.failed && it.date.day(build.zone) >= today }
                .map { it.copy(attributed = false) }
            events = (build.events + retained).sortedBy { it.date.order(build.zone) }
            items = events.asSequence().filter { it.date.instant == null || it.date.instant > build.reference }
                .distinctBy { it.item.id }.map { it.item }.toList()
            completedSignature = signature.takeIf { build.failed.isEmpty() }
            val outcome = when {
                build.failed.isEmpty() -> ReleaseCalendarRailOutcome.UPDATED
                retained.isNotEmpty() -> ReleaseCalendarRailOutcome.RETAINED_AFTER_TRANSIENT_FAILURE
                else -> ReleaseCalendarRailOutcome.PARTIAL_AFTER_TRANSIENT_FAILURE
            }
            return RailApply(items != previous, outcome)
        }
    }

    private data class RailBuild(
        val events: List<ReleaseEvent>, val failed: Set<String>, val reference: Instant, val zone: ZoneId,
    )
    private data class RailApply(val changed: Boolean, val outcome: ReleaseCalendarRailOutcome)

    private sealed interface MetaLookup {
        data class Found(val meta: JSONObject, val base: String) : MetaLookup
        object Missing : MetaLookup
        object TransientFailure : MetaLookup
    }

    private companion object {
        const val MAX_TITLES = 60
        const val MAX_CONCURRENT_FETCHES = 6
    }
}

/**
 * Fold already-resolved SIMKL plan-to-watch seeds into the calendar's watchlist seed list, BASE WINS: a
 * title already present in the library or local watchlist keeps its own entry (fresher engine/local meta)
 * and its SIMKL twin is dropped. Returns the new watchlist seed list for [ReleaseCalendarModel.refresh].
 *
 * Fail-closed on a SIMKL session change: the caller passes SIMKL items only for the CURRENT session
 * ([SimklRailsModel] `refresh` returns an empty list when the session epoch no longer matches), so a SIMKL
 * disconnect naturally drops these titles from Upcoming on the next Home refresh. Mirrors Apple
 * `SIMKLUpcomingSeeds.fold` (ReleaseCalendarModel.swift).
 */
internal fun foldSimklUpcomingSeeds(
    library: List<MetaItem>,
    watchlist: List<MetaItem>,
    simkl: List<MetaItem>,
): List<MetaItem> {
    if (simkl.isEmpty()) return watchlist
    val seen = (library + watchlist).mapTo(hashSetOf()) { "${it.type.id}:${it.id}" }
    return watchlist + simkl.filter { seen.add("${it.type.id}:${it.id}") }
}

internal fun upcomingMetaBases(addons: List<InstalledAddon>): List<String> = addons.asSequence()
    .filter { it.providesMeta && !it.isDisabled }
    .mapNotNull { addon ->
        val url = addon.transportUrl.toHttpUrlOrNull() ?: return@mapNotNull null
        val path = url.encodedPath.trimEnd('/').removeSuffix("/manifest.json").trimEnd('/')
        url.newBuilder()
            .encodedPath(path.ifEmpty { "/" })
            .query(null)
            .fragment(null)
            .build()
            .toString()
            .trimEnd('/')
    }
    .distinct()
    .toList()

internal fun withReleaseCalendarRails(
    rows: List<com.vortx.android.model.Catalog>,
    episodes: List<MetaItem>,
    movies: List<MetaItem>,
): List<com.vortx.android.model.Catalog> {
    val base = rows.filterNot { it.id == UPCOMING_EPISODES_CATALOG_ID || it.id == UPCOMING_MOVIES_CATALOG_ID }
    if (episodes.isEmpty() && movies.isEmpty()) return base
    val anchor = base.indexOfLast {
        it.id.startsWith("vortx.home.importedLists:") ||
            it.id.startsWith("vortx.home.mediaServers:")
    }
        .takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == SIMKL_WATCHLIST_CATALOG_ID }.takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == TRAKT_WATCHLIST_CATALOG_ID }.takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == BECAUSE_YOU_WATCHED_CATALOG_ID }.takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == TOP_PICKS_CATALOG_ID }.takeIf { it >= 0 }
        ?: base.indexOfFirst { it.id == "continue" }.takeIf { it >= 0 }
        ?: -1
    return base.toMutableList().apply {
        var insertion = anchor + 1
        if (episodes.isNotEmpty()) {
            add(insertion, com.vortx.android.model.Catalog(UPCOMING_EPISODES_CATALOG_ID, "Upcoming Episodes", episodes))
            insertion += 1
        }
        if (movies.isNotEmpty()) {
            add(insertion, com.vortx.android.model.Catalog(UPCOMING_MOVIES_CATALOG_ID, "Upcoming Movies", movies))
        }
    }
}

internal fun Response.fromCalendarSource(requested: HttpUrl) = priorResponse == null && request.url == requested

internal object HttpUpcomingMetaFetcher : UpcomingMetaFetcher {
    private const val TIMEOUT_MS = 12_000L
    private const val MAX_META_BYTES = 8 * 1024 * 1024
    private val client = OkHttpClient.Builder()
        .connectTimeout(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        .readTimeout(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        .callTimeout(TIMEOUT_MS, TimeUnit.MILLISECONDS)
        .followRedirects(true)
        .build()

    override suspend fun fetch(base: String, type: MediaType, id: String): UpcomingMetaResponse =
        suspendCancellableCoroutine { continuation ->
            val root = base.toHttpUrlOrNull()
            val url = root?.newBuilder()
                ?.addPathSegment("meta")
                ?.addPathSegment(type.id)
                ?.addPathSegment("$id.json")
                ?.build()
            if (url == null) {
                continuation.resume(UpcomingMetaResponse.Success(null))
                return@suspendCancellableCoroutine
            }
            val call = client.newCall(Request.Builder().url(url).get().build())
            val resumed = java.util.concurrent.atomic.AtomicBoolean(false)
            fun resumeOnce(result: UpcomingMetaResponse) {
                if (continuation.isActive && resumed.compareAndSet(false, true)) continuation.resume(result)
            }
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    resumeOnce(UpcomingMetaResponse.TransientFailure)
                }

                override fun onResponse(call: Call, response: Response) {
                    val result = try {
                        response.use {
                            val body = it.body
                            when {
                                !it.fromCalendarSource(url) || it.code == 404 -> UpcomingMetaResponse.Success(null)
                                !it.isSuccessful || body == null || body.contentLength() > MAX_META_BYTES -> {
                                    UpcomingMetaResponse.TransientFailure
                                }
                                else -> {
                                    val bytes = readBounded(body)
                                    if (bytes == null) {
                                        UpcomingMetaResponse.TransientFailure
                                    } else {
                                        runCatching { JSONObject(bytes.toString(Charsets.UTF_8)) }
                                            .fold(
                                                onSuccess = { parsed -> UpcomingMetaResponse.Success(parsed) },
                                                onFailure = { UpcomingMetaResponse.TransientFailure },
                                            )
                                    }
                                }
                            }
                        }
                    } catch (_: Exception) {
                        // Covers the whole read + Response.close path. A truncated body commonly throws from
                        // source.read; a close failure must terminate identically instead of escaping the
                        // callback and stranding the suspended coroutine (and its semaphore permit).
                        UpcomingMetaResponse.TransientFailure
                    }
                    resumeOnce(result)
                }
            })
        }

    private fun readBounded(body: ResponseBody): ByteArray? {
        val source = body.source()
        val buffer = Buffer()
        val limit = MAX_META_BYTES + 1L
        while (buffer.size < limit) {
            val read = source.read(buffer, limit - buffer.size)
            if (read == -1L) break
        }
        return if (buffer.size > MAX_META_BYTES) null else buffer.readByteArray()
    }
}
