package com.vortx.android.player

import com.vortx.android.downloads.isDownloadedPlaybackAdmissionCurrent
import com.vortx.android.engine.nativeDirectPlayable
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

/** Never give private playback a server reporting lease or permission to acquire a new file. */
internal fun StreamSource.isPrivateDirectSource(): Boolean =
    isFeatureCandidate && !isTorrent && !isMediaServer && vortxProvider == null &&
        infoHash == null && ytId == null && externalUrl == null && nzbUrl == null && nzbUrls.isEmpty() &&
        usenetServers.isEmpty() && usenetKnownHash == null && url != null && nativeDirectPlayable(this)?.url == url

/**
 * One tap, one file, one original viewer. The marker stays on every decoder copy even after
 * revocation. A late callback must never interpret a closed private session as a public play.
 */
class PrivatePlaybackSession private constructor(
    internal val owner: PlaybackOwnerToken,
    private val allowed: () -> Boolean,
) {
    private val claimed = AtomicBoolean()
    @Volatile private var closed = false
    internal val alive get() = !closed && owner.isActive

    /** The profile and room checks are made on the UI thread. Decoder workers read only [alive]. */
    internal fun current(): Boolean {
        if (!alive || !PlaybackOwnerEpoch.isCurrent(owner) || !allowed()) close()
        return alive
    }

    internal fun close() { closed = true }

    /** A missing source denotes a device download and must yield the full original download proof. */
    internal suspend fun acquire(source: StreamSource?, resolve: suspend () -> Playable?): Playable? {
        if (!claimed.compareAndSet(false, true)) return null
        var accepted = false
        var result: Playable? = null
        try {
            currentCoroutineContext().ensureActive()
            if (!current() || source?.isPrivateDirectSource() == false) return null
            val video = resolve() ?: return null
            result = video
            currentCoroutineContext().ensureActive()
            if (!current() || video.privateSession != null || !video.providerIsCurrent() ||
                video.isLive || video.isTrailer || video.isTorrent || video.viaStreamingServer ||
                video.playbackLease != null || video.providerRenewal != null || video.streamingServerRoute != null ||
                video.transportUrl != null || video.audioUrl != null || video.torrentObservation != null || video.liveProgramme != null) return null
            if (source == null) {
                if (!video.url.startsWith("file:") || video.downloadedPlaybackAdmission?.ownerToken !== owner ||
                    !isDownloadedPlaybackAdmissionCurrent(video)) return null
            } else if (video.url != source.url || video.downloadedPlaybackAdmission != null ||
                source.requestHeaders != video.headers || source.communityJsTransport != video.communityJsTransport) return null

            // Keep transport headers, media capabilities and the local file policy. Never lend
            // this mount a tracker identity, a source-learning receipt or a stored resume.
            val mounted = video.copy(
                privateSession = this, startPositionMs = 0L, mediaRef = null, watchPartyVideoId = null,
                playbackContext = video.playbackContext.takeIf { source == null }, mountIdentity = null,
                skipIdentity = null, posterUrl = null, episodeTitle = null, inheritedAudioIntent = null,
            )
            accepted = true
            return mounted
        } finally {
            if (!accepted) {
                close()
                result?.playbackLease?.close()
            }
        }
    }

    internal companion object {
        fun capture(allowed: () -> Boolean): PrivatePlaybackSession? {
            val owner = PlaybackOwnerEpoch.capture() ?: return null
            return PrivatePlaybackSession(owner, allowed).takeIf { it.current() }
        }
    }
}
