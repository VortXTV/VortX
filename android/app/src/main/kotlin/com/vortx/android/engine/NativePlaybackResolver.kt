package com.vortx.android.engine

import android.content.Context
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.ProviderRenewal
import com.vortx.android.debrid.ProviderSource
import com.vortx.android.debrid.TorBoxUsenetWaitElement
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.model.SubtitleRequestMetadata
import com.vortx.android.usenet.UsenetProviderStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext

/** Resolution-scoped and inherited by provider coroutines. Never attached to a source row or persisted. */
private object InstantBinge : AbstractCoroutineContextElement(Key) {
    object Key : CoroutineContext.Key<InstantBinge>
}

internal suspend fun <T> withBingeTransport(instantOnly: Boolean, resolve: suspend () -> T): T =
    if (instantOnly) withContext(InstantBinge) { resolve() } else resolve()

internal suspend fun requirePeerFallbackAllowed() {
    check(currentCoroutineContext()[InstantBinge.Key] == null) {
        "This episode has no matching cached link. Choose a source to continue."
    }
}

/** Platform resolution only. Credentials stay in their existing owner-scoped secure stores. */
internal fun interface NativePlaybackResolver {
    suspend fun resolve(source: StreamSource, episode: Episode?): Playable

    /** Captured repository owner/source admission, not a lookup of the currently selected profile. */
    suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean): Playable {
        currentCoroutineContext().ensureActive()
        if (!isCurrent()) throw CancellationException("Playback owner changed")
        val result = resolve(source, episode)
        try {
            currentCoroutineContext().ensureActive()
            if (!isCurrent()) throw CancellationException("Playback owner changed")
            return result
        } catch (failure: Throwable) {
            result.playbackLease?.close()
            throw failure
        }
    }

    /** Playback authority outlives this resolve Job and is independent of newer source loads/prewarm. */
    suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
        playbackIsCurrent: () -> Boolean): Playable {
        currentCoroutineContext().ensureActive()
        if (!playbackIsCurrent()) throw CancellationException("Playback owner changed")
        val result = resolve(source, episode, isCurrent)
        try {
            currentCoroutineContext().ensureActive()
            if (!playbackIsCurrent()) throw CancellationException("Playback owner changed")
            return result
        } catch (failure: Throwable) {
            result.playbackLease?.close()
            throw failure
        }
    }

    /**
     * [permitsUsenetFallbackCreate] is true only for a source the viewer tapped. It alone lets a usenet play
     * start the one cloud download its account gets per NZB after the viewer's own providers failed. A
     * resolver without such a leg ignores it.
     */
    suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
        playbackIsCurrent: () -> Boolean, permitsUsenetFallbackCreate: Boolean): Playable =
        resolve(source, episode, isCurrent, playbackIsCurrent)
}

internal fun nativeDirectPlayable(source: StreamSource): Playable? {
    if (source.isTorrent || source.isUsenet) return null
    val url = source.directPlaybackUrl(source.id.substringBefore('#')) ?: return null
    return Playable(url, source.title, headers = source.requestHeaders,
        externalSubtitles = source.externalSubtitles, externalSubtitleTracks = source.externalSubtitleTracks,
        communityJsTransport = source.communityJsTransport)
}

internal class AndroidNativePlaybackResolver(context: Context) : NativePlaybackResolver {
    private val context = context.applicationContext
    private val keys by lazy { DebridKeys(this.context) }
    private val resolver by lazy { DebridResolver(keys) }
    private val coordinator by lazy { DebridCoordinator(resolver = resolver, keys = keys, appContext = this.context,
        usenetProviderStore = UsenetProviderStore(this.context, keys::readDownloadOwner, keys::mutateCurrentUsenetOwner), nativeUsenetEnabled = true) }

    override suspend fun resolve(source: StreamSource, episode: Episode?): Playable = resolve(source, episode, { true }, { true })

    override suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean): Playable =
        resolve(source, episode, isCurrent, { true })

    override suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
        playbackIsCurrent: () -> Boolean): Playable = resolve(source, episode, isCurrent, playbackIsCurrent, false)

    override suspend fun resolve(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
        playbackIsCurrent: () -> Boolean, permitsUsenetFallbackCreate: Boolean): Playable {
        if (!isCurrent()) throw CancellationException("Playback owner changed")
        // Capture the user choice before debrid/network work. Never adopt a newer server after I/O.
        val selectedServer = if (source.isTorrent) StreamingServerSelectionStore.instance(context).capture() else null
        val direct = nativeDirectPlayable(source)
        val retry = currentCoroutineContext()[ProviderRenewal]
        val playable = when {
            retry != null -> {
                val renewed = if (source.isUsenet) {
                    val target = source.usenetResolveTarget(episode)
                    val hashes = target.knownHash?.let(::listOf) ?: target.nzbUrls.map(resolver::usenetIdentifier)
                    resolver.renewPlaying(retry, true, hashes, target.episode, target.fileIdx, target.fileMustInclude)
                } else {
                    check(source.isTorrent)
                    val target = source.debridResolveTarget(source.id.substringBefore('#'), episode)
                    resolver.renewPlaying(retry, false, listOf(target.infoHash), target.episode, target.fileIdx, null)
                }
                Playable(renewed, source.title)
            }
            direct != null -> direct
            source.isUsenet -> {
                val target = source.usenetResolveTarget(episode)
                // The viewer's TorBox wait, handed down by the detail page; only a tapped source ever reads it.
                val tappedWait = if (permitsUsenetFallbackCreate) currentCoroutineContext()[TorBoxUsenetWaitElement]?.wait else null
                val result = try {
                    coordinator.resolvePlaybackRef(DebridCoordinator.DebridCandidate(nzbUrl = target.nzbUrl,
                        nzbUrls = target.nzbUrls, usenetServers = target.servers,
                        usenetKnownHash = target.knownHash, fileMustInclude = target.fileMustInclude, fileIdx = target.fileIdx), target.episode,
                        playbackIsCurrent = isCurrent, usenetWait = tappedWait,
                        playbackLifetimeIsCurrent = playbackIsCurrent,
                        permitsUsenetFallbackCreate = permitsUsenetFallbackCreate)
                } catch (cancel: CancellationException) { throw cancel }
                catch (error: Exception) { throw usenetPlaybackFailure(error) }
                    ?: throw usenetPlaybackFailure(DebridResolver.DebridException.NoKey)
                Playable(result.url, source.title, playbackLease = result.progressiveSession)
            }
            source.isTorrent -> {
                val target = source.debridResolveTarget(source.id.substringBefore('#'), episode)
                require(Regex("[a-fA-F0-9]{40}").matches(target.infoHash)) { "Invalid torrent identity" }
                require(target.fileIdx == null || target.fileIdx >= 0) { "Invalid torrent file" }
                val url = resolver.resolve(infoHash = target.infoHash, episode = target.episode, fileIdx = target.fileIdx)
                if (url != null) Playable(url, source.title)
                else {
                    // A "cached" marker is only a hint. Never create a P2P route on an automatic cache miss.
                    requirePeerFallbackAllowed()
                    if (!isCurrent() || !com.vortx.android.debrid.claimProviderPlay())
                        throw DebridResolver.DebridException.NotCached
                    val fallbackFileIdx = checkNotNull(nativeTorrentFallbackFileIndex(target.fileIdx, episode != null)) {
                        "This source could not be resolved for the selected episode. Choose another source or check your debrid account."
                    }
                    if (selectedServer != null) {
                        resolveSelectedStreamingServerTorrent(selectedServer, target.infoHash, fallbackFileIdx,
                            source.title, isCurrent, playbackIsCurrent)
                    } else {
                        val base = if (VortxServer.streamingEnabled(context)) VortxServer.startIfNeeded(context) else null
                        checkNotNull(base) { "Native torrent server is unavailable; configure debrid or choose a streaming server in Playback settings" }
                        Playable("$base/${target.infoHash.lowercase()}/${fallbackFileIdx}", source.title, viaStreamingServer = true, isTorrent = true)
                    }
                }
            }
            else -> throw UnsupportedOperationException("This native source type cannot be resolved")
        }
        val provider = currentCoroutineContext()[ProviderSource]
        return playable.copy(providerRenewal = retry ?: provider?.renewal, providerAdmission = provider?.admission,
            isDolbyVision = StreamRanking.isDolbyVision(source), isAtmos = StreamRanking.isAtmos(source),
            subtitleMetadata = SubtitleRequestMetadata(source.filename, source.videoHash, source.videoSize))
    }
}
