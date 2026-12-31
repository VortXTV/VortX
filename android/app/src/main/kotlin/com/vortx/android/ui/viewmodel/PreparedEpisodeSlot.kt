package com.vortx.android.ui.viewmodel

import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.engine.BingeCandidates
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.player.PlayerSourceSwitchResolution
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.produceIn
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext
import com.vortx.android.diagnostics.DiagnosticRedaction
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.player.warm.NextVideoSlot
import com.vortx.android.player.warm.PreparedTransport
import com.vortx.android.player.warm.PreparedTransportPolicy
import com.vortx.android.player.warm.PreparedTransportProbe
import com.vortx.android.player.warm.TransportReceipt
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.player.NextEpisodePreloadPolicy
import com.vortx.android.engine.StreamRanking

/** Mapping an owned playable must retire it if validation or construction rejects the result. */
internal fun <T> Result<Playable>.mapOwnedPlayable(transform: (Playable) -> T): Result<T> = fold(
    onSuccess = { playable ->
        try { Result.success(transform(playable)) } catch (failure: Throwable) {
            runCatching { playable.playbackLease?.close() }
            if (failure is CancellationException) throw failure
            Result.failure(failure)
        }
    },
    onFailure = { Result.failure(it) },
)

internal data class PreparedEpisodeAuthority(
    val episodeId: String,
    val profileId: String,
    val owner: ContinueWatchingOwner,
    val sourceRequest: SourceRequestFence.Token?,
    val prewarmGeneration: Long,
    val debridOwner: DebridOwnerToken?,
    val credentialRevision: Long,
    val audioRevision: Long,
    val access: PreparedEpisodeAccess,
) {
    fun accepts(current: PreparedEpisodeAuthority): Boolean = this == current && sourceRequest === current.sourceRequest
}

/** Shared only across the pending slot and host-resolution owners during their explicit transfer. */
internal class PreparedPlaybackLease(private val resource: AutoCloseable) : AutoCloseable {
    private var closed = false
    override fun close() {
        val release = synchronized(this) { if (closed) false else { closed = true; true } }
        if (release) resource.close()
    }
}

/** The watched installation may have finished while unrelated sources are still arriving. */
internal fun StreamLoadUpdate.completeEpisodeReply(target: Episode, installation: SourceInstallation?): Boolean {
    if (installation == null || sourcePublicationId.isNullOrBlank() || selectionOnly || timedOut || manualMovieRowsOnly ||
        groups.none { group -> group.streams.any { it.sourceInstallation === installation } }) return false
    val receipt = settledEpisodeSources[installation]
    return if (receipt == null) terminal && selectionReady && loaded == total
        else receipt.id == target.id && receipt.season == target.season && receipt.episode == target.episode
}

internal class PreparedEpisode(
    val episodeId: String,
    val source: StreamSource,
    playable: Playable,
    val preparation: SourcePreparation,
    private val remaining: ReceiveChannel<StreamLoadUpdate>? = null,
    val completePublication: String? = null,
    val verifiedDeliveries: List<StreamSource> = emptyList(),
    watchedSeries: String? = null,
) : AutoCloseable {
    val hasPendingSources get() = remaining != null
    fun stopBackgroundSources() { remaining?.cancel() }

    /** Continue the same lookup after host acceptance. Retiring the foreground also retires the producer. */
    suspend fun followSources(current: () -> Boolean, publish: (StreamLoadUpdate) -> Unit) {
        val replies = remaining ?: return
        try {
            while (true) {
                // A late provider failure leaves the admitted rows intact.
                val update = replies.receiveCatching().getOrNull() ?: return
                currentCoroutineContext().ensureActive()
                if (!current() || !preparation.isCurrent() || update.sourcePublicationId != preparation.sourcePublicationId) return
                publish(update)
                if (update.terminal) return
            }
        } finally { replies.cancel() }
    }

    val playable = playable.copy(playbackLease = playable.playbackLease?.let(::PreparedPlaybackLease))
    val nextVideo = NextVideoSlot(episodeId, this.playable, source.videoSize, preparation.groups.singleOrNull { group ->
        source.sourceInstallation != null && group.streams.any { it === source }
    }?.base, watchedSeries = watchedSeries)
    private var closed = false
    override fun close() {
        synchronized(this) { if (closed) return; closed = true }
        remaining?.cancel()
        nextVideo.close()
        try { playable.playbackLease?.close() } finally { preparation.close() }
    }
}

/** Both automatic and manual hosts consume the same prepared value through the acknowledged handoff. */
internal fun preparedEpisodeHandoff(
    prepared: PreparedEpisode,
    playable: Playable = prepared.playable.copy(startPositionMs = 0L),
    commitGate: PlayerSourceSwitchCommitGate,
    isCurrent: () -> Boolean,
    install: (List<StreamGroup>) -> Unit,
    rollback: () -> Unit,
    onPublished: () -> Unit = {},
): PlayerSourceSwitchResolution {
    var adoption: com.vortx.android.data.SourcePreparationAdoption? = null
    return PlayerSourceSwitchResolution(playable, prepared.source, commitGate,
        commitAuthorityIsCurrent = { isCurrent() && prepared.preparation.isCurrent() },
        commitAccepted = {
            adoption = checkNotNull(prepared.preparation.adopt()) { "Prepared episode expired" }
            install(requireNotNull(adoption).groups)
        },
        commitRejected = {
            try { adoption?.rollback(); rollback() } finally { prepared.close() }
        },
        commitPublished = { try { adoption?.commitPublished() } finally { onPublished() } })
}

/**
 * Single prepared value; a claimed ticket stays fenced until acceptance or a newer intent invalidates it. A value
 * keeps for thirty minutes (Apple `preparedValueMaxAge`); the final URL its probe captured keeps its own ten minute
 * limit ([PreparedTransportPolicy.MAX_AGE_MS]), which the re-warms ([rewarm]) keep fresh.
 */
internal class PreparedEpisodeSlot<C : Any>(
    private val isAuthorityCurrent: (C) -> Boolean,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val freshnessMs: Long = FRESHNESS_MS,
    // Include device sleep in selection age. Final URL timestamps keep their engine clock.
    private val selectionNowMs: () -> Long = nowMs,
    private val warmTorrent: suspend (Playable) -> Boolean =
        com.vortx.android.engine.StreamingServerTransport::warmPreparedTorrent,
    /** The user agent of the engine that would open a final URL, or null to never probe (no such engine, switch off). */
    private val transportUserAgent: () -> String? = { null },
    private val probeTransport: (url: String, userAgent: String) -> TransportReceipt = { url, userAgent ->
        PreparedTransportProbe.probe(url, userAgent, TRANSPORT_PROBE_BYTES, TRANSPORT_PROBE_TIMEOUT_MS)
    },
) {
    data class Ticket<C>(val generation: Long, val capture: C) {
        val publication = CompletableDeferred<Unit>()
    }

    /** The view owns the lookup because the preload task retires as soon as the host can claim it. */
    class Advance(val scope: CoroutineScope, val matches: (StreamLoadUpdate) -> Boolean)

    /** A per-file group can change only after the full batch, with a live decoder check at resolution. */
    class CompleteChoice(
        val choose: (List<StreamGroup>) -> List<StreamSource>,
        val verifiedReply: ((StreamLoadUpdate) -> Boolean)? = null,
        val accepts: (StreamSource, Playable) -> Boolean,
    )

    private suspend fun awaitSelection(preparation: SourcePreparation, replies: ReceiveChannel<StreamLoadUpdate>,
        advance: Advance, ready: (StreamLoadUpdate) -> Boolean): StreamLoadUpdate? {
        for (update in replies) {
            // One installation can settle before the rest of the picker. An exact direct match
            // is enough to stage the opening, even when the viewer hasn't pressed Next yet.
            if (ready(update) || update.sourcePublicationId != null &&
                update.sourcePublicationId == preparation.sourcePublicationId && advance.matches(update)) return update
        }
        return null
    }

    @Synchronized fun pendingTicket(): Ticket<C>? =
        active?.takeIf { readyAt == null && !it.publication.isCompleted && accepts(it) }

    /** [transport] is the final URL the ready value's probe captured, if any; the claimer decides whether to open it. */
    data class Claim<C>(val ticket: Ticket<C>, val episode: PreparedEpisode, val transport: PreparedTransport? = null)
    /** A read of the ready value for the next episode's prefetch arm; the value stays in the slot. */
    data class Peek(val episode: PreparedEpisode, val transport: PreparedTransport?) {
        val playable: Playable get() = episode.playable
    }
    private var generation = 0L
    private var active: Ticket<C>? = null
    private var ready: PreparedEpisode? = null
    // Retained through claim: a delayed host must not adopt a value after its freshness window.
    private var readyAt: Long? = null
    private var readyTransport: PreparedTransport? = null
    // The ready value's probe has finished (or none runs): its final URL can no longer change.
    private var readyTransportSettled = false

    @Synchronized fun invalidate() {
        generation++
        active = null
        val previous = ready
        ready = null
        readyAt = null
        readyTransport = null
        readyTransportSettled = false
        previous?.let { runCatching { it.close() } }
    }

    @Synchronized fun begin(capture: C): Ticket<C> {
        invalidate()
        return Ticket(++generation, capture).also { active = it }
    }

    @Synchronized fun accepts(ticket: Ticket<C>): Boolean =
        active === ticket && isAuthorityCurrent(ticket.capture) &&
            (readyAt?.let { selectionNowMs() - it in 0L until freshnessMs } != false)

    @Synchronized fun pauseVideoRead() {
        ready?.stopBackgroundSources()
        ready?.nextVideo?.pauseLoading()
    }

    @Synchronized fun stopVideo() {
        ready?.stopBackgroundSources()
        ready?.nextVideo?.close()
    }

    /** Re-select once before spending bytes on a pick that cannot survive the advance and countdown. */
    @Synchronized fun retireExpiringSelection(episodeId: String, positionMs: Long, durationMs: Long) {
        val at = readyAt ?: return
        if (ready?.episodeId != episodeId ||
            !NextEpisodePreloadPolicy.isTransportRewarmEligible(positionMs, durationMs)) return
        val age = selectionNowMs() - at
        if (age < 0 || age >= freshnessMs - (durationMs - positionMs) - NextEpisodePreloadPolicy.ADVANCE_MARGIN_MS) invalidate()
    }

    @Synchronized fun hasReady(episodeId: String): Boolean {
        val value = ready ?: return false
        if (active?.let(::accepts) != true || !value.preparation.isCurrent()) {
            invalidate()
            return false
        }
        return value.episodeId == episodeId
    }

    @Synchronized fun claim(episodeId: String): Claim<C>? {
        if (!hasReady(episodeId)) return null
        return Claim(requireNotNull(active), requireNotNull(ready), readyTransport).also {
            ready = null
            readyTransport = null
            readyTransportSettled = false
        }
    }

    /**
     * The ready value for the prefetch arm, only once it can no longer change before the advance: its probe has
     * finished, and it stays claimable for [holdMs] more (the rest of the file plus the advance margin), so no
     * expiry or re-preparation can replace it. Never claims; the advance still claims it as before.
     */
    @Synchronized fun peekSettled(episodeId: String, holdMs: Long): Peek? {
        if (!hasReady(episodeId) || !readyTransportSettled) return null
        val at = readyAt ?: return null
        val age = selectionNowMs() - at
        if (age < 0 || age >= freshnessMs - holdMs.coerceAtLeast(0L)) return null
        return Peek(requireNotNull(ready), readyTransport)
    }

    /** The ready value for [episodeId], read without claiming it (the persisted Up next pick records it). */
    @Synchronized fun peek(episodeId: String): PreparedEpisode? =
        ready?.takeIf { it.episodeId == episodeId && hasReady(episodeId) }

    /** The warm the ready value for [episodeId] got when it became ready, so the only one it may get again. */
    @Synchronized fun retained(episodeId: String): NextEpisodePreloadPolicy.Retained {
        val value = ready?.takeIf { it.episodeId == episodeId } ?: return NextEpisodePreloadPolicy.Retained.NONE
        return PreparedValueRewarm.retained(value, readyTransport, probing = transportUserAgent() != null)
    }

    /**
     * Warms the ready value for [episodeId] again, in place: the same torrent through the streaming server, or the
     * same probe of a link that is not a debrid link, whose final URL then replaces the old one. It never resolves
     * again. Only a link that answers 404 or 410 is gone, and the value is dropped; a 403, a busy server, a timeout
     * or any other answer keeps it (a 403 can be a rate limit). Returns whether the value is still ready.
     */
    suspend fun rewarm(episodeId: String): Boolean {
        val value = synchronized(this) { ready?.takeIf { it.episodeId == episodeId && hasReady(episodeId) } }
            ?: return false
        when (synchronized(this) { retained(episodeId) }) {
            NextEpisodePreloadPolicy.Retained.NONE -> Unit
            NextEpisodePreloadPolicy.Retained.RAW_TORRENT -> {
                val warmed = warmTorrent(value.playable)
                DiagnosticsLog.log("binge", "next prepare warm kind=rewarm target=" +
                    "${DiagnosticRedaction.identityToken(value.episodeId)} torrent=${if (warmed) "warm" else "cold"}")
            }
            NextEpisodePreloadPolicy.Retained.TRANSPORT -> {
                synchronized(this) { if (ready === value) readyTransportSettled = false }
                try {
                    val status = captureTransport(value, kind = "rewarm")
                    if (PreparedValueRewarm.isGone(status)) synchronized(this) { if (ready === value) dropReady() }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    DiagnosticsLog.log("binge", "next prepare transport rewarm=none reason=${failure.javaClass.simpleName}")
                } finally {
                    synchronized(this) { if (ready === value) readyTransportSettled = true }
                }
            }
        }
        return synchronized(this) { ready === value && hasReady(episodeId) }
    }

    /** The ready value's link is gone: no advance may open it. The ticket stays, so a newer preparation can run. */
    private fun dropReady() {
        val previous = ready
        ready = null
        readyAt = null
        readyTransport = null
        readyTransportSettled = false
        previous?.let { runCatching { it.close() } }
    }

    /**
     * The real timer covers source fanout AND resolution, even when playback ticks cease. [selectionTimeoutMs]
     * bounds the wait for the settled source set inside it, so the remainder stays reserved for resolution.
     * [alternates] are the ranked rows behind the pick: when the pick is a hash whose resolve failed or that
     * [admitResolved] refuses, the next of them is tried ([BingeCandidates]).
     */
    suspend fun prepare(
        ticket: Ticket<C>,
        episodeId: String,
        preparation: SourcePreparation,
        choose: (List<StreamGroup>) -> StreamSource?,
        timeoutMs: Long = 15_000L,
        selectionTimeoutMs: Long = timeoutMs,
        admitResolved: (Playable) -> Boolean = { true },
        alternates: (List<StreamGroup>) -> List<StreamSource> = { emptyList() },
        advance: Advance? = null,
        completeChoice: CompleteChoice? = null,
        watchedSeriesFor: (PlaybackContext?) -> String? = { null },
    ): Boolean {
        var remaining: ReceiveChannel<StreamLoadUpdate>? = null
        var produced: PreparedEpisode? = null
        var retained = false
        try {
            retained = withTimeoutOrNull(timeoutMs) {
                if (!accepts(ticket) || !preparation.isCurrent()) return@withTimeoutOrNull false
                val selected = withTimeoutOrNull(selectionTimeoutMs.coerceIn(0L, timeoutMs)) {
                    val updates = preparation.updates()
                    // An ordinary same-group match still wins early. If it misses, keep this lookup
                    // alive until it can prove a single file against the entire raw publication.
                    fun ready(update: StreamLoadUpdate) = update.selectionReady &&
                        (completeChoice == null || update.terminal || choose(update.groups) != null)
                    if (advance == null) updates.firstOrNull { ready(it) }
                    else {
                        // Each receipt is a complete snapshot. Keep only the latest during host handoff.
                        val replies = updates.buffer(Channel.CONFLATED).produceIn(advance.scope)
                        remaining = replies
                        awaitSelection(preparation, replies, advance, ::ready)
                    }
                } ?: return@withTimeoutOrNull false
                if (selected.selectionReady) {
                    remaining?.cancel()
                    remaining = null
                }
                if (!accepts(ticket) || !preparation.isCurrent()) return@withTimeoutOrNull false
                val groups = preparation.groups
                val ordinary = choose(groups)
                val complete = completeChoice?.takeIf {
                    ordinary == null && !selected.selectionOnly && !selected.timedOut && selected.sourcePublicationId != null &&
                        selected.sourcePublicationId == preparation.sourcePublicationId && selected.groups == groups &&
                        (it.verifiedReply?.invoke(selected) ?: (selected.terminal && selected.selectionReady && selected.loaded == selected.total))
                }
                suspend fun resolve(candidate: StreamSource): Result<Playable> =
                    if (!accepts(ticket) || !preparation.isCurrent()) Result.failure(CancellationException("Preparation expired"))
                    else preparation.resolve(candidate)
                val verified = complete?.choose?.invoke(groups).orEmpty().take(BingeCandidates.LIMIT)
                val picked = when {
                    complete != null -> BingeCandidates.firstVerified(verified, { row, video ->
                        admitResolved(video) && complete.accepts(row, video)
                    }, ::resolve)
                    ordinary != null -> BingeCandidates.firstPlayable(BingeCandidates.ordered(ordinary, alternates(groups)),
                        { candidate, result -> candidate.isTorrent && result.getOrNull()?.let { !admitResolved(it) } != false },
                        ::resolve)
                    else -> null
                }
                val (source, resolved) = picked ?: return@withTimeoutOrNull false
                val playable = resolved.getOrNull() ?: return@withTimeoutOrNull false
                val value = PreparedEpisode(episodeId, source, playable, preparation, remaining,
                    selected.sourcePublicationId.takeIf { complete != null }, verified,
                    watchedSeriesFor(playable.playbackContext)).also { produced = it }
                currentCoroutineContext().ensureActive()
                if (!accepts(ticket) || !preparation.isCurrent() || !admitResolved(playable)) return@withTimeoutOrNull false
                if (complete != null && (selected.sourcePublicationId != preparation.sourcePublicationId ||
                        source !in complete.choose(preparation.groups) || !complete.accepts(source, playable)))
                    return@withTimeoutOrNull false
                if (playable.isTorrent && !warmTorrent(playable)) return@withTimeoutOrNull false
                currentCoroutineContext().ensureActive()
                synchronized(this@PreparedEpisodeSlot) {
                    if (!accepts(ticket) || !preparation.isCurrent() || playable.url.isBlank()) false else {
                        ready = value
                        readyAt = selectionNowMs()
                        readyTransport = null
                        readyTransportSettled = false
                        true
                    }
                }
            } == true
            if (retained) produced?.let { value ->
                ticket.publication.complete(Unit)
                try {
                    captureTransport(value)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    // The value stays ready on its add-on link; only the final-URL shortcut is lost.
                    DiagnosticsLog.log("binge", "next prepare transport capture=none reason=${failure.javaClass.simpleName}")
                } finally {
                    synchronized(this) { if (ready === value) readyTransportSettled = true }
                }
            }
            return retained
        } finally {
            if (!retained) {
                remaining?.cancel()
                synchronized(this) { if (ready === produced) ready = null }
                runCatching { produced?.close() ?: preparation.close() }
            }
        }
    }

    /**
     * After the value is ready (so a slow probe can never cost the preparation), read one bounded range of its
     * link with the opening engine's identity and keep the final URL the policy admits, for this value only.
     * Returns the probe's status, or null when no probe ran. A re-warm whose link is gone keeps nothing.
     */
    private suspend fun captureTransport(value: PreparedEpisode, kind: String = "prepare"): Int? {
        val playable = value.playable
        if (!PreparedTransportPolicy.probes(playable)) return null
        val userAgent = transportUserAgent() ?: return null
        val receipt = withContext(Dispatchers.IO) { runInterruptible { probeTransport(playable.url, userAgent) } }
        val target = DiagnosticRedaction.identityToken(value.episodeId)
        DiagnosticsLog.log("binge", "next prepare warm kind=$kind target=$target ${receipt.logFields()}")
        if (kind == "rewarm" && PreparedValueRewarm.isGone(receipt.statusCode)) {
            DiagnosticsLog.log("binge", "next prepare transport target=$target gone=${receipt.statusCode}")
            return receipt.statusCode
        }
        val capture = PreparedTransportPolicy.capture(playable.url, playable.headers, value.source.videoSize, receipt,
            value.episodeId, nowMs())
        // A re-warm that captures nothing keeps the earlier capture, which still ages from its own capture time.
        val kept = synchronized(this) {
            (ready === value).also {
                if (it) readyTransport = capture.transport ?: readyTransport.takeIf { kind == "rewarm" }
            }
        }
        val outcome = capture.transport?.let { "capture=final host=${it.host ?: "-"}" }
            ?: "capture=none reason=${capture.rejection?.wire ?: "-"}"
        DiagnosticsLog.log("binge", "next prepare transport target=$target $outcome kept=$kept")
        return receipt.statusCode
    }

    companion object {
        /** A prepared value is never consumed when older than this (Apple `preparedValueMaxAge`). */
        const val FRESHNESS_MS = NextEpisodePreloadPolicy.SELECTION_FRESHNESS_MS
        private const val TRANSPORT_PROBE_BYTES = 1 shl 20
        private const val TRANSPORT_PROBE_TIMEOUT_MS = 8_000
    }
}

/**
 * Which warm a ready value may get again. Only one it already got when it became ready: a raw torrent's warm
 * through the streaming server, or the probe of a headerless link an engine probes. A debrid link is never warmed
 * again (a resolved hash, an add-on link or final host naming a debrid service, or a debrid tag in the title), so a
 * re-warm can never touch a debrid account.
 */
internal object PreparedValueRewarm {
    /** The only answers that prove a link gone (Apple `PreparedEpisodeRewarmPolicy.verdict`). */
    private val GONE_STATUSES = setOf(404, 410)

    fun isGone(statusCode: Int?): Boolean = statusCode != null && statusCode in GONE_STATUSES
    private val NOT_DEBRID = setOf(StreamRanking.ServiceProvider.UNKNOWN, StreamRanking.ServiceProvider.EASYNEWS)

    fun retained(value: PreparedEpisode, transport: PreparedTransport?, probing: Boolean): NextEpisodePreloadPolicy.Retained {
        val playable = value.playable
        if (playable.isTorrent) return NextEpisodePreloadPolicy.Retained.RAW_TORRENT
        if (!probing || !PreparedTransportPolicy.probes(playable)) return NextEpisodePreloadPolicy.Retained.NONE
        if (isDebrid(value.source, listOfNotNull(value.source.url, playable.url, transport?.url))) {
            return NextEpisodePreloadPolicy.Retained.NONE
        }
        return NextEpisodePreloadPolicy.Retained.TRANSPORT
    }

    fun isDebrid(source: StreamSource, links: List<String>): Boolean {
        if (source.isTorrent || source.isUsenet || !source.infoHash.isNullOrBlank()) return true
        val text = listOfNotNull(source.title, source.description, source.quality, source.filename, source.addon)
            .joinToString(" ").lowercase()
        if (StreamRanking.provider(text) !in NOT_DEBRID) return true
        return links.any(SourceWarmer::mentionsDebrid)
    }
}
