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
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.usenet.UsenetProviderStore
import com.vortx.android.usenet.NzbPlaybackLifetime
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
    if (source.archive != null || source.isTorrent || source.isUsenet) return null
    val url = source.directPlaybackUrl(source.id.substringBefore('#')) ?: return null
    val proof = source.communityJsAdmission
    if (source.communityJsTransport != (proof != null) || proof?.invoke(source) == false) return null
    return Playable(url, source.title, headers = source.requestHeaders,
        externalSubtitles = source.externalSubtitles, externalSubtitleTracks = source.externalSubtitleTracks,
        communityJsTransport = source.communityJsTransport,
        providerAdmission = proof?.let { grant -> { grant(source) } })
}

/** Authenticated polling stays on the resolver worker. A UI handoff rechecks only the original mount and
 * owner revision, never the presentation JSON, the transient source selection or the resolve Job. */
internal class NativePlaybackLifetime(
    private val mounted: () -> VortxNativeSession,
    private val session: VortxNativeSession,
    private val owner: VortxNativeOwner,
) : () -> Boolean {
    override fun invoke() = try { mounted() === session && session.acceptsMediaOwner(owner) } catch (_: Exception) { false }
    fun retained() = mounted() === session && session.retainsPlaybackOwner(owner)
}

/** Preserve all three proofs only for embedded media. Other routes keep their original admission. */
internal fun mediaAdmission(provider: (() -> Boolean)?, local: (() -> Boolean)?,
    playbackIsCurrent: () -> Boolean): (() -> Boolean)? {
    if (local == null) return provider
    val live = if (playbackIsCurrent is NativePlaybackLifetime) playbackIsCurrent::retained else playbackIsCurrent
    return { provider?.invoke() != false && live() && local() }
}

/** The picker can reopen and select the same profile while a viewer keeps an old Info panel. */
internal fun nzbPlaybackLifetime(worker: () -> Boolean, retained: (() -> Boolean)?,
    profileAccess: () -> Any?): NzbPlaybackLifetime {
    val viewer = PlaybackOwnerEpoch.capture()
    val access = profileAccess()
    return NzbPlaybackLifetime(worker) {
        viewer != null && PlaybackOwnerEpoch.isCurrent(viewer) && access != null &&
            profileAccess() === access && retained?.invoke() == true
    }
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
        playbackIsCurrent: () -> Boolean, permitsUsenetFallbackCreate: Boolean): Playable =
        com.vortx.android.debrid.withTorrentInstallation(source) {
            resolveInstalled(source, episode, isCurrent, playbackIsCurrent, permitsUsenetFallbackCreate)
        }

    private suspend fun resolveInstalled(source: StreamSource, episode: Episode?, isCurrent: () -> Boolean,
        playbackIsCurrent: () -> Boolean, permitsUsenetFallbackCreate: Boolean): Playable {
        check(source.archive == null) { "Archive playback is unavailable" }
        if (!isCurrent()) throw CancellationException("Playback owner changed")
        val guarded = VortxServer.protectedRuntime
        val epoch = if (guarded != null || source.isTorrent) PlaybackOwnerEpoch.capture() else null
        // Capture the user choice before debrid/network work. Never adopt a newer server after I/O.
        val server = if (source.isTorrent) StreamingServerSelectionStore.instance(context).movieSelection() else null
        val selectedServer = server?.first
        val direct = nativeDirectPlayable(source)
        var playbackMetadata = source
        val retry = currentCoroutineContext()[ProviderRenewal]
        val held = currentCoroutineContext()[com.vortx.android.debrid.ExistingTorrentRequest]
        var localAdmission: (() -> Boolean)? = direct?.takeIf { it.communityJsTransport }?.let { it::providerIsCurrent }
        val playable = when {
            held != null -> {
                check(source === held.source && source.isTorrent && retry == null)
                val target = source.debridResolveTarget(source.id.substringBefore('#'), episode)
                val route = held.route
                check(route.hash.equals(target.infoHash, true))
                fun current() = isCurrent() && playbackIsCurrent() && route.current()
                val chosen = currentCoroutineContext()[com.vortx.android.debrid.ChosenEpisodeTorrent]
                val opened = if (chosen == null) {
                    resolver.resolveExistingTorrent(source, route.service, target.episode,
                        route.owner, route.revision, route.profile, ::current)
                } else {
                    check(chosen.source === source && chosen.target == episode)
                    resolver.resolveChosenEpisode(held, checkNotNull(target.episode), ::current)
                }
                Playable(opened.url, source.title)
            }
            retry != null -> {
                val renewed = if (source.isUsenet) {
                    val target = source.usenetResolveTarget(episode)
                    val hashes = target.knownHash?.let(::listOf) ?: target.nzbUrls.map(resolver::usenetIdentifier)
                    resolver.renewPlaying(retry, true, hashes, target.episode, target.fileIdx, target.fileMustInclude,
                        source.sourceInstallation?.usenetRouteSlot)
                } else {
                    check(source.isTorrent)
                    val target = source.debridResolveTarget(source.id.substringBefore('#'), episode)
                    resolver.renewPlaying(retry, false, listOf(target.infoHash), target.episode, target.fileIdx, null,
                        source.sourceInstallation?.usenetRouteSlot)
                }
                Playable(renewed, source.title)
            }
            direct != null -> direct
            source.isUsenet -> {
                val target = source.usenetResolveTarget(episode)
                val lifetime = playbackIsCurrent as? NativePlaybackLifetime
                val nzbOwner = nzbPlaybackLifetime(playbackIsCurrent, lifetime?.let { it::retained }) {
                    com.vortx.android.profile.ProfileStore.sharedOrNull()?.preparedPlaybackAccess
                }
                // The viewer's TorBox wait, handed down by the detail page; only a tapped source ever reads it.
                val tappedWait = if (permitsUsenetFallbackCreate) currentCoroutineContext()[TorBoxUsenetWaitElement]?.wait else null
                val result = try {
                    coordinator.resolvePlaybackRef(DebridCoordinator.DebridCandidate(nzbUrl = target.nzbUrl,
                        nzbUrls = target.nzbUrls, usenetServers = target.servers, source = source,
                        usenetKnownHash = target.knownHash, fileMustInclude = target.fileMustInclude, fileIdx = target.fileIdx), target.episode,
                        playbackIsCurrent = {
                            isCurrent() && (guarded == null || (epoch != null && PlaybackOwnerEpoch.isCurrent(epoch)))
                        }, usenetWait = tappedWait,
                        playbackLifetimeIsCurrent = nzbOwner,
                        permitsUsenetFallbackCreate = permitsUsenetFallbackCreate)
                } catch (cancel: CancellationException) { throw cancel }
                catch (error: Exception) { throw usenetPlaybackFailure(error) }
                    ?: throw usenetPlaybackFailure(DebridResolver.DebridException.NoKey)
                localAdmission = result.localAdmission
                if (guarded != null && result.isNativeFile && (epoch == null || !PlaybackOwnerEpoch.isCurrent(epoch) ||
                        localAdmission?.invoke() != true || !isCurrent() || !playbackIsCurrent())) {
                    result.progressiveSession?.close()
                    throw CancellationException("Playback owner changed")
                }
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
                    currentCoroutineContext()[PeerDownloadSelection]?.let { selection ->
                        val lifetime = playbackIsCurrent as? NativePlaybackLifetime
                        fun embedded() = !VortxServer.protectedTrial && VortxServer.protectedRuntime == null &&
                            VortxServer.streamingEnabled(context) &&
                            StreamingServerSelectionStore.instance(context).capture() == null
                        val profiles = com.vortx.android.profile.ProfileStore.sharedOrNull()
                        val access = profiles?.preparedPlaybackAccess
                        val account = keys.ownerToken()
                        val revision = DebridKeys.credentialRevision.value
                        val services = account?.let(keys::torrentServices)
                        if (epoch == null || selectedServer != null || guarded != null || lifetime == null ||
                            account == null || services == null || profiles == null || access == null ||
                            !PeerDownloadSelection.noProvider(services, services.first)) {
                            throw IllegalStateException("Choose a direct file or an indexed torrent on the built-in server.")
                        }
                        fun retained() = lifetime.retained() && embedded() && profiles.preparedPlaybackAccess === access &&
                            profiles.active?.isKids == false && revision == DebridKeys.credentialRevision.value
                        fun permitted() = peerAdmission {
                            retained() && PeerDownloadSelection.noProvider(keys.torrentServices(account), services.first)
                        }
                        if (!isCurrent() || !peerAdmission { retained() && selection.selected() }) {
                            throw IllegalStateException("Choose Download again from Sources.")
                        }
                        throw PeerDownloadOffer(epoch, target.infoHash.lowercase(), checkNotNull(target.fileIdx),
                            selection, ::retained, ::permitted)
                    }
                    if (!isCurrent() || !com.vortx.android.debrid.claimProviderPlay())
                        throw DebridResolver.DebridException.NotCached
                    val explicit = nativeTorrentFallbackFileIndex(target.fileIdx, episode != null, movie = null)
                    check(explicit != null || episode == null) {
                        "This source could not be resolved for the selected episode. Choose another source or check your debrid account."
                    }
                    val chooser = currentCoroutineContext()[MovieFileChooser]
                    val hash = target.infoHash.lowercase()
                    val gesture = com.vortx.android.debrid.claimedProviderPlayCurrent()
                    fun viewerCurrent() = epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) && server?.second?.invoke() == true
                    if (explicit == null) check(chooser != null && viewerCurrent() && gesture()) {
                        "Select the movie again from Sources or choose an indexed file."
                    }
                    suspend fun movieFile(local: LocalMovieServer?): MovieTorrentFile {
                        fun retained() = viewerCurrent() && local?.retained?.invoke() != false &&
                            (local == null || VortxServer.protectedRuntime === guarded)
                        fun admitted() = gesture() && playbackIsCurrent() && local?.admitted?.invoke() != false
                        val file = resolveMovieFile(source, hash, checkNotNull(chooser), ::retained, ::admitted) {
                            StreamingServerTransport.movieManifest(selectedServer, local, hash) { retained() && admitted() }
                        }
                        localAdmission = ::retained
                        playbackMetadata = file.playbackMetadata(source)
                        return file
                    }
                    if (selectedServer != null) {
                        if (explicit != null) resolveSelectedStreamingServerTorrent(selectedServer, hash, explicit,
                            source.title, isCurrent, playbackIsCurrent)
                        else {
                            val file = movieFile(null)
                            resolveSelectedStreamingServerTorrent(selectedServer, hash, file.index,
                                source.title, isCurrent, playbackIsCurrent) { _, _, _ -> StreamingServerPreparedFile(file.name) }
                        }
                    } else {
                        if (guarded != null && (epoch == null || !PlaybackOwnerEpoch.isCurrent(epoch)))
                            throw CancellationException("Playback owner changed")
                        val enabled = VortxServer.streamingEnabled(context)
                        val session = if (enabled) guarded?.await()?.takeIf { it.authority.epoch === epoch } else null
                        val base = when {
                            !enabled -> null
                            guarded == null -> VortxServer.awaitStartIfNeeded(context)
                            else -> session?.let {
                                localAdmission = it::mediaCurrent
                                it.origin
                            }
                        }
                        checkNotNull(base) { "Native torrent server is unavailable; configure debrid or choose a streaming server in Playback settings" }
                        if (guarded != null && (localAdmission?.invoke() != true ||
                                !isCurrent() || !playbackIsCurrent())) throw CancellationException("Playback owner changed")
                        val checked = if (explicit == null) movieFile(session?.movieServer() ?: VortxServer.movieServer(base)) else null
                        val fallbackFileIdx = checkNotNull(nativeTorrentFallbackFileIndex(target.fileIdx, episode != null, checked))
                        val grant = if (guarded == null) VortxServer.transferObservation(base, hash, fallbackFileIdx, epoch, target.fileIdx)
                        else checkNotNull(session).transferObservation(hash, fallbackFileIdx, target.fileIdx) {
                            VortxServer.protectedRuntime === guarded
                        }
                        if (checked != null) check(grant != null && localAdmission?.invoke() == true) {
                            "The streaming server changed. Choose the movie again."
                        }
                        Playable("$base/$hash/$fallbackFileIdx", source.title, viaStreamingServer = true, isTorrent = true,
                            torrentObservation = grant)
                    }
                }
            }
            else -> throw UnsupportedOperationException("This native source type cannot be resolved")
        }
        val provider = currentCoroutineContext()[ProviderSource]
        return playable.copy(providerRenewal = retry ?: provider?.renewal,
            torrentFile = provider?.torrentFile?.takeIf { source.isTorrent && !playable.isTorrent && it.ref.url == playable.url },
            providerAdmission = mediaAdmission(provider?.admission, localAdmission, playbackIsCurrent),
            isDolbyVision = StreamRanking.isDolbyVision(playbackMetadata), isAtmos = StreamRanking.isAtmos(playbackMetadata),
            subtitleMetadata = SubtitleRequestMetadata(playbackMetadata.filename, playbackMetadata.videoHash, playbackMetadata.videoSize))
    }
}
