package com.vortx.android.ui.viewmodel

import com.vortx.android.data.SourcePreparation
import com.vortx.android.engine.BingeCandidates
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.player.PlayerSourceSwitchResolution
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext
import com.vortx.android.diagnostics.DiagnosticRedaction
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.player.warm.PreparedTransport
import com.vortx.android.player.warm.PreparedTransportPolicy
import com.vortx.android.player.warm.PreparedTransportProbe
import com.vortx.android.player.warm.TransportReceipt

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

internal class PreparedEpisode(
    val episodeId: String,
    val source: StreamSource,
    playable: Playable,
    val preparation: SourcePreparation,
) : AutoCloseable {
    val playable = playable.copy(playbackLease = playable.playbackLease?.let(::PreparedPlaybackLease))
    private var closed = false
    override fun close() {
        synchronized(this) { if (closed) return; closed = true }
        try { playable.playbackLease?.close() } finally { preparation.close() }
    }
}

/** Both automatic and manual hosts consume the same prepared value through the acknowledged handoff. */
internal fun preparedEpisodeHandoff(
    prepared: PreparedEpisode,
    playable: Playable = prepared.playable,
    commitGate: PlayerSourceSwitchCommitGate,
    isCurrent: () -> Boolean,
    install: (List<StreamGroup>) -> Unit,
    rollback: () -> Unit,
): PlayerSourceSwitchResolution {
    var adoption: com.vortx.android.data.SourcePreparationAdoption? = null
    return PlayerSourceSwitchResolution(playable.copy(startPositionMs = 0L), prepared.source, commitGate,
        commitAuthorityIsCurrent = { isCurrent() && prepared.preparation.isCurrent() },
        commitAccepted = {
            adoption = checkNotNull(prepared.preparation.adopt()) { "Prepared episode expired" }
            install(requireNotNull(adoption).groups)
        },
        commitRejected = {
            try { adoption?.rollback(); rollback() } finally { prepared.close() }
        },
        commitPublished = { adoption?.commitPublished() })
}

/** Single prepared value; a claimed ticket stays fenced until acceptance or a newer intent invalidates it. */
internal class PreparedEpisodeSlot<C : Any>(
    private val isAuthorityCurrent: (C) -> Boolean,
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val freshnessMs: Long = 120_000L,
    private val warmTorrent: suspend (Playable) -> Boolean =
        com.vortx.android.engine.StreamingServerTransport::warmPreparedTorrent,
    /** The user agent of the engine that would open a final URL, or null to never probe (no such engine, switch off). */
    private val transportUserAgent: () -> String? = { null },
    private val probeTransport: (url: String, userAgent: String) -> TransportReceipt = { url, userAgent ->
        PreparedTransportProbe.probe(url, userAgent, TRANSPORT_PROBE_BYTES, TRANSPORT_PROBE_TIMEOUT_MS)
    },
) {
    data class Ticket<C>(val generation: Long, val capture: C)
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
            (readyAt?.let { nowMs() - it < freshnessMs } != false)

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
        if (nowMs() - at + holdMs.coerceAtLeast(0L) >= freshnessMs) return null
        return Peek(requireNotNull(ready), readyTransport)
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
    ): Boolean {
        var produced: PreparedEpisode? = null
        var retained = false
        try {
            retained = withTimeoutOrNull(timeoutMs) {
                withTimeoutOrNull(selectionTimeoutMs.coerceIn(0L, timeoutMs)) {
                    preparation.updates().first { it.selectionReady }
                } ?: return@withTimeoutOrNull false
                if (!accepts(ticket) || !preparation.isCurrent()) return@withTimeoutOrNull false
                val pick = choose(preparation.groups) ?: return@withTimeoutOrNull false
                val candidates = BingeCandidates.ordered(pick, alternates(preparation.groups))
                val (source, resolved) = BingeCandidates.firstPlayable(candidates, { candidate, result ->
                    candidate.isTorrent && result.getOrNull()?.let { !admitResolved(it) } != false
                }) { preparation.resolve(it) } ?: return@withTimeoutOrNull false
                val playable = resolved.getOrNull() ?: return@withTimeoutOrNull false
                val value = PreparedEpisode(episodeId, source, playable, preparation).also { produced = it }
                currentCoroutineContext().ensureActive()
                if (!accepts(ticket) || !preparation.isCurrent() || !admitResolved(playable)) return@withTimeoutOrNull false
                if (playable.isTorrent && !warmTorrent(playable)) return@withTimeoutOrNull false
                currentCoroutineContext().ensureActive()
                synchronized(this@PreparedEpisodeSlot) {
                    if (!accepts(ticket) || !preparation.isCurrent() || playable.url.isBlank()) false else {
                        ready = value
                        readyAt = nowMs()
                        readyTransport = null
                        readyTransportSettled = false
                        true
                    }
                }
            } == true
            if (retained) produced?.let { value ->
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
                synchronized(this) { if (ready === produced) ready = null }
                runCatching { produced?.close() ?: preparation.close() }
            }
        }
    }

    /**
     * After the value is ready (so a slow probe can never cost the preparation), read one bounded range of its
     * link with the opening engine's identity and keep the final URL the policy admits, for this value only.
     */
    private suspend fun captureTransport(value: PreparedEpisode) {
        val playable = value.playable
        if (!PreparedTransportPolicy.probes(playable)) return
        val userAgent = transportUserAgent() ?: return
        val receipt = withContext(Dispatchers.IO) { runInterruptible { probeTransport(playable.url, userAgent) } }
        val target = DiagnosticRedaction.identityToken(value.episodeId)
        DiagnosticsLog.log("binge", "next prepare warm kind=prepare target=$target ${receipt.logFields()}")
        val capture = PreparedTransportPolicy.capture(playable.url, playable.headers, value.source.videoSize, receipt,
            value.episodeId, nowMs())
        val kept = synchronized(this) {
            (ready === value).also { if (it) readyTransport = capture.transport }
        }
        val outcome = capture.transport?.let { "capture=final host=${it.host ?: "-"}" }
            ?: "capture=none reason=${capture.rejection?.wire ?: "-"}"
        DiagnosticsLog.log("binge", "next prepare transport target=$target $outcome kept=$kept")
    }

    private companion object {
        const val TRANSPORT_PROBE_BYTES = 1 shl 20
        const val TRANSPORT_PROBE_TIMEOUT_MS = 8_000
    }
}
