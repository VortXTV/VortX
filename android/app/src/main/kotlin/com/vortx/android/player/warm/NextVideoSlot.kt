package com.vortx.android.player.warm

import com.vortx.android.engine.SourceDecisions
import com.vortx.android.model.Playable
import com.vortx.android.player.NextEpisodePreloadPolicy
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

/** One candidate, owned by the prepared episode. Claim never waits for network I/O. */
internal class NextVideoSlot(
    private val episode: String,
    private val selected: Playable,
    private val expectedSize: Long?,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val wallMs: () -> Long = System::currentTimeMillis,
    private val connection: (String, () -> Boolean) -> NextVideoRequests = { agent, current ->
        NextVideoRequests(agent, current = current)
    },
) : AutoCloseable {
    private var retired = false
    private var attempts = 0
    private var startedAt = 0L
    private var startedWall = 0L
    private var loading: NextVideoRequests? = null
    private var ready: NextVideoPlayback? = null

    @Synchronized
    fun needsRead(): Boolean = !retired && loading == null && attempts < 2 &&
        (attempts == 0 || ready?.let { !fresh(it) } == true)

    @Synchronized
    fun start(
        scope: CoroutineScope, playing: Playable, positionMs: Long, durationMs: Long,
        userAgent: String?, enabled: Boolean, canRequest: () -> Boolean = { true }, current: () -> Boolean,
    ): Job? {
        if (retired || !enabled || !scope.isActive || userAgent.isNullOrBlank() ||
            !NextEpisodePreloadPolicy.isTransportRewarmEligible(positionMs, durationMs) ||
            playing.mountIdentity == null || playing.watchPartyVideoId.isNullOrBlank() ||
            playing.watchPartyVideoId == episode || playing.url == selected.url || playing.isLive || playing.isTrailer ||
            episode.isBlank() || selected.playbackLease != null || selected.transportUrl != null ||
            !NextVideoPlayback.eligible(selected) || loading != null || !current()) return null

        val held = ready
        // A long pause can outlive the delivery URL. Refresh an expired success once, never poll a failure.
        if (held != null && !fresh(held)) {
            if (durationMs - positionMs > held.renewWithinMs) return null
            held.close()
            ready = null
        } else if (attempts > 0) return null
        if (attempts >= 2) return null
        attempts++
        startedAt = nowMs()
        startedWall = wallMs()
        val reads = connection(userAgent, current)
        reads.pendingAccess = canRequest
        loading = reads
        return scope.launch(Dispatchers.IO) {
            suspendCancellableCoroutine<Unit> { pending ->
                // Call.execute() can be in DNS, TLS or a body read when the player goes away.
                pending.invokeOnCancellation { cancelLoading(reads) }
                var candidate: NextVideoPlayback? = null
                try {
                    if (SourceDecisions.warmingEnabled) {
                        if (!SourceDecisions.warm(positionMs, durationMs, retry = held != null,
                                current = pending.isActive && current() && canRequest(),
                                sameEpisode = playing.watchPartyVideoId == episode, live = playing.isLive))
                            throw java.io.IOException("Preparation unavailable")
                        reads.checkCurrent()
                    }
                    val video = NextVideoBuffer.load(reads, selected.url, expectedSize,
                        context = selected.playbackContext?.takeIf { it.videoId == episode })
                    reads.checkCurrent()
                    if (!canRequest() || held?.confirms(video) == false) throw java.io.IOException("Preparation expired")
                    reads.pendingAccess = null
                    val player = NextVideoPlayback(reads, video, wallMs)
                    candidate = player
                    synchronized(this@NextVideoSlot) {
                        if (pending.isActive && loading === reads && !retired && current() && fresh(player)) {
                            ready = player
                            candidate = null
                            loading = null
                        }
                    }
                } catch (_: Exception) {
                    // A declined, cancelled or stale read never invalidates the original playable.
                } finally {
                    candidate?.close()
                }
                pending.resume(Unit)
            }
        }.also { job ->
            // A scope may already be cancelled before the IO dispatcher starts.
            job.invokeOnCompletion { cancelLoading(reads) }
        }
    }

    @Synchronized
    private fun cancelLoading(reads: NextVideoRequests) {
        if (loading === reads) {
            loading = null
            reads.close()
        }
    }

    /** A handover can cancel the outstanding read, never an issued playback lease. */
    @Synchronized
    fun pauseLoading() {
        loading?.let { cancelLoading(it) }
    }

    private fun fresh(video: NextVideoPlayback) =
        PreparedTransportPolicy.isFresh(startedAt, nowMs()) &&
            PreparedTransportPolicy.isFresh(startedWall, wallMs()) && video.usable()

    @Synchronized
    fun adopt(incoming: Playable, enabled: Boolean): Playable {
        if (!retired && enabled && episode == incoming.watchPartyVideoId && selected.url == incoming.url &&
            incoming.transportUrl == null && incoming.playbackLease == null) {
            val video = ready
            if (video != null && fresh(video)) {
                val mounted = runCatching { video.attach(incoming, startedAt) }.getOrNull()
                if (mounted != null) {
                    ready = null
                    retired = true
                    return mounted
                }
            }
        }
        close()
        return incoming
    }

    @Synchronized
    override fun close() {
        retired = true
        loading?.close()
        loading = null
        ready?.close()
        ready = null
    }
}
