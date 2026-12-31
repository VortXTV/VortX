package com.vortx.android.player.warm

import com.vortx.android.debrid.DebridResolver
import com.vortx.android.engine.PublicAddressPolicy
import com.vortx.android.engine.SourceDecisions
import com.vortx.android.model.Playable
import com.vortx.android.player.NextEpisodePreloadPolicy
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import kotlin.coroutines.resume

/** Owned by one mounted video. A second preparation cannot erase evidence from its first lookup. */
internal class EpisodeRedirectConflicts {
    private val rejected = mutableSetOf<String>()
    @Synchronized fun reject(episode: String) { rejected.add(episode) }
    @Synchronized fun permits(episode: String) = episode !in rejected
}

// A six-minute range read is allowed for a named media file on a direct delivery path.
// Unlike an actual episode switch, an unfamiliar route or query must wait for playback.
private val mediaFolder = Regex("""(?i)m|media|files?|videos?|episodes?""")
private val actionHost = Regex("""(?:^|[.-])(?:playback|play|resolve|resolver|api|gateway)(?:$|[.-])""")
private val signedField = Regex("""(?i)token|sig|signature|policy|key-pair-id|expires|expire|expiry|exp|x-(?:amz|goog)-(?:algorithm|credential|date|expires|signedheaders|signature|security-token)""")
private val signedValue = Regex("""[a-zA-Z0-9._~@+/-]+={0,2}""")

/** One candidate, owned by the prepared episode. Claim never waits for network I/O. */
internal class NextVideoSlot(
    private val episode: String,
    private val selected: Playable,
    private val expectedSize: Long?,
    addonBase: String?,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val wallMs: () -> Long = System::currentTimeMillis,
    private val watchedSeries: String? = null,
    private val connection: (String, () -> Boolean) -> NextVideoRequests = { agent, current ->
        NextVideoRequests(agent, current = current)
    },
) : AutoCloseable {
    // The installation base is available only from the live preparation. Never persist it or
    // include it in a failure. A stored handle alone cannot authorize a speculative request.
    private val installation = addonBase?.toHttpUrlOrNull()
    private var retired = false
    private var conflicts = EpisodeRedirectConflicts()
    private var attempts = 0
    private var startedAt = 0L
    private var startedWall = 0L
    private var loading: NextVideoRequests? = null
    private var ready: NextVideoPlayback? = null

    private fun mayRead(url: HttpUrl): Boolean {
        val context = selected.playbackContext?.takeIf { it.videoId == episode && it.isSeriesEpisode &&
            it.hasExplicitSeason && it.hasExplicitEpisode } ?: return false
        val base = installation ?: return false
        val host = url.host.trimEnd('.')
        if (host == base.host.trimEnd('.') || actionHost.containsMatchIn(host)) return false
        // A provider may use a different host while carrying its installation configuration
        // in the delivery path. Do not send that configuration ahead of a real play.
        val settings = base.pathSegments.asSequence().filter { it.length >= 6 && it != "manifest.json" } +
            (0 until base.querySize).asSequence().mapNotNull { base.queryParameterValue(it)?.takeIf(String::isNotBlank) }
        if (settings.any { token -> url.pathSegments.any { token in it } ||
                (0 until url.querySize).any { token == url.queryParameterValue(it) } }) return false
        val leaf = url.pathSegments.last()
        val extension = leaf.substringAfterLast('.', "").lowercase()
        if (!url.isHttps || url.username.isNotEmpty() || url.password.isNotEmpty() || url.fragment != null ||
            url.host == "localhost" || url.host.endsWith(".localhost") || url.host.endsWith(".local") ||
            SourceWarmer.mentionsDebrid(url.host) ||
            runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(url.host) }.isFailure ||
            extension !in mediaExtensions || extension == "m3u8" || extension == "mpd" ||
            leaf.any { it in "/\\?#%;&" || it.isISOControl() } ||
            url.pathSegments.dropLast(1).any { !mediaFolder.matches(it) } ||
            !url.episodeLinkAgrees(context, watchedSeries) ||
            episodeFileClaim(leaf, DebridResolver.Episode(context.season!!, context.episode!!)) != true) return false
        val seen = hashSetOf<String>()
        return (0 until url.querySize).all { index ->
            val key = url.queryParameterName(index).lowercase()
            val value = url.queryParameterValue(index).orEmpty()
            seen.add(key) && (signedField.matches(key) && signedValue.matches(value) && ".." !in value ||
                EpisodeLinkQuery.isCoordinate(key) && value.all(Char::isDigit))
        }
    }

    @Synchronized
    fun needsRead(): Boolean = !retired && loading == null && attempts < 2 &&
        (attempts == 0 || ready?.let { !fresh(it) } == true)

    @Synchronized
    fun start(
        scope: CoroutineScope, playing: Playable, positionMs: Long, durationMs: Long,
        userAgent: String?, enabled: Boolean, canRequest: () -> Boolean = { true },
        redirects: EpisodeRedirectConflicts = conflicts, current: () -> Boolean,
    ): Job? {
        // Even if this replacement never starts a read, its later adoption must fail too.
        if (!redirects.permits(episode)) conflicts.reject(episode)
        if (!conflicts.permits(episode)) return null
        if (retired || !enabled || !scope.isActive || userAgent.isNullOrBlank() ||
            !NextEpisodePreloadPolicy.isTransportRewarmEligible(positionMs, durationMs) ||
            playing.mountIdentity == null || playing.watchPartyVideoId.isNullOrBlank() ||
            playing.watchPartyVideoId == episode || playing.url == selected.url || playing.isLive || playing.isTrailer ||
            episode.isBlank() || selected.playbackLease != null || selected.transportUrl != null ||
            !NextVideoPlayback.eligible(selected) || loading != null || !current() ||
            selected.url.toHttpUrlOrNull()?.let(::mayRead) != true) return null

        // A new CDN can serve the verified episode at play. Only the origin the viewer has
        // already opened can initiate a background read. The redirect policy still applies.
        val from = playing.url.toHttpUrlOrNull() ?: return null
        val to = selected.url.toHttpUrlOrNull() ?: return null
        if (from.scheme != to.scheme || from.host != to.host || from.port != to.port) return null

        val held = ready
        // A long pause can outlive the delivery URL. Refresh an expired success once, never poll a failure.
        if (held != null && !fresh(held)) {
            if (durationMs - positionMs > held.renewWithinMs) return null
            held.close()
            ready = null
        } else if (attempts > 0) return null
        if (attempts >= 2) return null
        conflicts = redirects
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
                        context = selected.playbackContext?.takeIf { it.videoId == episode },
                        watchedSeries = watchedSeries, onEpisodeConflict = { redirects.reject(episode) }, mayRead = ::mayRead)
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
                    // Ordinary read failures keep the original playable. An explicit conflict vetoes it above.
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
    fun adopt(incoming: Playable, enabled: Boolean): Playable? {
        if (episode == incoming.watchPartyVideoId && selected.url == incoming.url &&
            incoming.transportUrl?.toHttpUrlOrNull()?.episodeLinkAgrees(selected.playbackContext, watchedSeries) == false)
            conflicts.reject(episode)
        if (!conflicts.permits(episode)) {
            close()
            return null
        }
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
