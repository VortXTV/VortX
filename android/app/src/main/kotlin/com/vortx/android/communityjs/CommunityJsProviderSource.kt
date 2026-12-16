package com.vortx.android.communityjs

import android.content.Context
import com.vortx.android.catalog.CatalogTmdbEdge
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.model.ExternalSubtitle
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive

internal class CommunityJsRefreshJobOwner {
    private val lock = Any()
    private var active: Job? = null

    fun replace(next: Job) = synchronized(lock) {
        active?.cancel()
        active = next
    }

    fun cancel() = synchronized(lock) {
        active?.cancel()
        active = null
    }
}

internal class CommunityJsGenerationFence {
    private val lock = Any()
    private var active = -1L

    private var ticket = Any()
    fun begin(generation: Long) = synchronized(lock) {
        active = generation
        Any().also { ticket = it }
    }

    fun publishIfCurrent(generation: Long, expected: Any? = null, publish: () -> Unit): Boolean = synchronized(lock) {
        if (generation < 0L || active != generation || (expected != null && expected !== ticket)) false else { publish(); true }
    }

    fun invalidate() = synchronized(lock) { active += 1L }
}

/** Auxiliary source which turns enabled community-provider results into ordinary ranked source groups. */
class CommunityJsProviderSource internal constructor(
    private val store: CommunityJsProviderStore,
    private val resolveTmdbId: suspend (String?, String) -> String?,
    private val execute: suspend (CommunityJsRuntime.Invocation) -> CommunityJsRuntime.Result,
    private val viewerChanges: Flow<*> = emptyFlow<Unit>(),
) {
    constructor(context: Context) : this(
        CommunityJsProviderStore(context), ::lookupTmdbId, CommunityJsRuntime(context)::execute,
        ProfileStore.sharedOrNull()?.pickerRoster ?: emptyFlow<Unit>(),
    )
    private val _groups = MutableStateFlow<List<StreamGroup>>(emptyList())
    val groups: StateFlow<List<StreamGroup>> = _groups
    private val _epoch = MutableStateFlow(0)
    val epoch: StateFlow<Int> = _epoch
    private val _settled = MutableStateFlow(true)
    val settled: StateFlow<Boolean> = _settled
    private val generationFence = CommunityJsGenerationFence()
    private val refreshJobs = CommunityJsRefreshJobOwner()
    private var revocation: Job? = null

    fun refresh(
        scope: CoroutineScope,
        imdbId: String?,
        mediaType: String,
        season: Int?,
        episode: Int?,
        requestGeneration: Long,
    ) {
        val ticket = generationFence.begin(requestGeneration)
        revocation?.cancel()
        refreshJobs.cancel()
        _groups.value = emptyList()
        _epoch.value += 1
        val admission = store.admission()
        if (admission == null || requestGeneration < 0) {
            _settled.value = true
            return
        }
        _settled.value = false
        revocation = scope.launch(start = CoroutineStart.UNDISPATCHED) {
            merge(store.changes, viewerChanges).first { !store.current(admission) }
            generationFence.publishIfCurrent(requestGeneration, ticket) {
                refreshJobs.cancel()
                _groups.value = emptyList()
                _epoch.value += 1
                _settled.value = true
            }
        }
        val next = scope.launch(Dispatchers.IO, start = CoroutineStart.LAZY) {
            fun allowed() = isActive && store.current(admission)
            val providers = store.providers(admission).filter { it.supports(mediaType) }
            val tmdbId = if (providers.isEmpty() || !allowed()) null else resolveTmdbId(imdbId, mediaType)
            val result = buildList {
                if (tmdbId != null) for (provider in providers) {
                    if (!allowed()) break
                    val invocation = CommunityJsRuntime.Invocation(provider, tmdbId, mediaType, season, episode, admitted = ::allowed)
                    val outcome = execute(invocation)
                    if (outcome is CommunityJsRuntime.Result.Success && allowed()) {
                        // Playback can outlive this refresh coroutine. Keep only its viewer and grant proof.
                        val authorizer = store
                        mapGroup(provider, outcome.streams) { authorizer.current(admission) }?.let(::add)
                    }
                }
            }
            generationFence.publishIfCurrent(requestGeneration, ticket) {
                _groups.value = if (allowed()) result else emptyList()
                _epoch.value += 1
                _settled.value = true
            }
        }
        refreshJobs.replace(next)
        next.start()
    }

    fun reset() {
        revocation?.cancel()
        revocation = null
        refreshJobs.cancel()
        generationFence.invalidate()
        _groups.value = emptyList()
        _epoch.value += 1
        _settled.value = true
    }

    /** Releases the in-flight provider execution when the detail owner is being destroyed. */
    fun close() = reset()

    companion object {
        private suspend fun lookupTmdbId(imdbId: String?, mediaType: String): String? {
            val imdb = imdbId?.takeIf { it.startsWith("tt") } ?: return null
            val result = CatalogTmdbEdge.getJson("/find/$imdb?external_source=imdb_id") ?: return null
            val arrayKey = if (mediaType == "tv") "tv_results" else "movie_results"
            return result.optJSONArray(arrayKey)?.optJSONObject(0)?.optInt("id", 0)?.takeIf { it > 0 }?.toString()
        }

        internal fun mapGroup(provider: CommunityJsProviderStore.Provider, streams: List<CommunityJsRuntime.ProviderStream>,
                              granted: (() -> Boolean)? = null): StreamGroup? {
            val mapped = streams.mapIndexed { index, stream ->
                val providerLabel = stream.name ?: provider.name
                val title = listOfNotNull(providerLabel, stream.quality).joinToString(" · ").ifBlank { provider.name }
                val description = listOfNotNull(stream.title, stream.quality, stream.size).joinToString(" · ").ifBlank { null }
                val row = StreamSource(
                    id = "community-js:${provider.id}:$index:${stream.url.hashCode()}",
                    addon = provider.name,
                    title = title,
                    description = description,
                    quality = stream.quality,
                    url = stream.url,
                    vortxProvider = "community-js:${provider.id}",
                    communityJsTransport = true,
                    requestHeaders = stream.headers.toMap(),
                    externalSubtitles = stream.subtitles.map(CommunityJsRuntime.Subtitle::url),
                    externalSubtitleTracks = stream.subtitles.map { ExternalSubtitle(it.url, it.headers, it.language, it.name) },
                )
                if (granted == null) row else row.copy(communityJsAdmission = { candidate ->
                    candidate.communityJsTransport && candidate.vortxProvider == row.vortxProvider &&
                        candidate.id == row.id && candidate.url == row.url && candidate.requestHeaders == row.requestHeaders &&
                        candidate.externalSubtitles == row.externalSubtitles && candidate.externalSubtitleTracks == row.externalSubtitleTracks &&
                        granted()
                })
            }
            return mapped.takeIf { it.isNotEmpty() }?.let {
                StreamGroup(addon = provider.name, streams = it, base = "community-js:${provider.id}",
                    pinOrigin = com.vortx.android.sources.SourcePinOrigin.local("jsplugin:" + provider.id))
            }
        }

        /** Appends provider groups after built-in source lanes, then the existing ranker chooses final order. */
        fun merge(groups: List<StreamGroup>, providers: List<StreamGroup>): List<StreamGroup> {
            if (providers.isEmpty()) return groups
            // Header names are case-insensitive. Values and the configured URL stay exact, in memory only.
            fun request(stream: StreamSource) = stream.url?.let { url ->
                url to stream.requestHeaders.map { it.key.lowercase() to it.value }
                    .sortedWith(compareBy({ it.first }, { it.second }))
            }
            val seen = groups.flatMap { it.streams }.mapNotNull(::request).toHashSet()
            val fresh = providers.mapNotNull { group ->
                val streams = group.streams.filter { stream -> request(stream)?.let(seen::add) == true }
                group.copy(streams = streams).takeIf { it.streams.isNotEmpty() }
            }
            return groups + fresh
        }
    }
}
