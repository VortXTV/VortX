package com.vortx.android.engine

import com.vortx.android.player.NextEpisodePreloadPolicy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.time.TimeSource

internal const val NATIVE_PROVIDER_METADATA_BUDGET_MS = 20_000L
internal const val NATIVE_PROVIDER_STREAM_BUDGET_MS = 40_000L

/** Stream aggregation can outlast metadata; each budget starts only after its FIFO slot is admitted. */
internal fun nativeProviderBudgetMs(resource: VortxResourceRequest.Resource): Long =
    if (resource == VortxResourceRequest.Resource.STREAM) NATIVE_PROVIDER_STREAM_BUDGET_MS
    else NATIVE_PROVIDER_METADATA_BUDGET_MS
internal const val NATIVE_PROVIDER_BODY_BYTES = 8_388_608L
internal const val NATIVE_RESOURCE_RESULT_BYTES = 33_554_432L

/** Only the already running metadata peer may fill an empty description. Keep a second
 * clear of the detail screen's twelve-second watchdog, even for a late first answer. */
internal fun episodePeerWaitMs(requestAgeMs: Long, firstAgeMs: Long): Long =
    minOf(450L - firstAgeMs, 11_000L - requestAgeMs).coerceAtLeast(0L)

/** A series progress write must carry an actual video target, never a guessed title-level fallback. */
internal fun nativePlaybackIdentityCanRecord(context: com.vortx.android.model.PlaybackContext): Boolean =
    context.contentId.isNotBlank() && context.videoId.isNotBlank() && context.type in setOf("movie", "series") &&
        (context.type != "series" || context.videoId != context.contentId)

internal data class NativeProviderLeg(val request: VortxResourceRequest, val addon: VortxResourceAddon,
                                      private val originalMovie: VortxResourceRequest? = null,
                                      var watchedEpisode: Boolean = false) {
    val budgetMs: Long get() = if (watchedEpisode && request.resource == VortxResourceRequest.Resource.STREAM)
        NextEpisodePreloadPolicy.WANTED_ADDON_ATTEMPT_TIMEOUT_MS else nativeProviderBudgetMs(request.resource)
    @Volatile var servedRequest = request
        private set

    // One settlement for this installation. Rejoin both admission queues on an empty reply,
    // sharing the original stream deadline and never retrying a timeout, failure or malformed row.
    // Two reads may race. Only publish the movie ID of the winning response.
    fun accept(page: VortxResourceSnapshot) {
        if (page.request == originalMovie || page.request == request) servedRequest = page.request
    }

    suspend fun read(permits: Semaphore, load: suspend (NativeProviderLeg) -> VortxResourceSnapshot): VortxResourceSnapshot {
        val original = originalMovie ?: return permits.withPermit { load(this) }
        require(request.resource == VortxResourceRequest.Resource.STREAM && request.type == "movie" &&
            original == request.copy(id = original.id) && original.id != request.id)
        val (started, first) = permits.withPermit { TimeSource.Monotonic.markNow() to load(this) }
        if (!first.singleEmptyStream || first.request != request ||
            first.groups.singleOrNull()?.addonId != addon.id || first.sourceUrls[addon.id] != addon.transportUrl) return first
        val remaining = budgetMs - started.elapsedNow().inWholeMilliseconds
        val retry = withTimeoutOrNull(remaining) {
            permits.withPermit { load(NativeProviderLeg(original, addon, watchedEpisode = watchedEpisode)) }
        } ?: return first
        require(retry.ownerId == first.ownerId && retry.request == original)
        return retry
    }
}
internal data class NativeProviderUpdate(val pages: List<VortxResourceSnapshot>, val settled: Int, val total: Int,
    val settledByResource: Map<VortxResourceRequest.Resource, Int> = emptyMap(),
    val waitingForWatchedEpisode: Boolean = false) {
    val pending: Boolean get() = settled < total
    fun resourceSettled(resource: VortxResourceRequest.Resource, requested: Int): Boolean =
        requested == 0 || (settledByResource[resource] ?: 0) >= requested
}

/** A resource owns its aggregate allowance; one large peer never reduces every provider's body limit. */
internal class NativeProviderResultBudget(private val limit: Long = NATIVE_RESOURCE_RESULT_BYTES) {
    private val used = mutableMapOf<VortxResourceRequest.Resource, Long>()
    fun admit(page: VortxResourceSnapshot): VortxResourceSnapshot = page.copy(groups = page.groups.map { group ->
        if (group.status != "ready") group else {
            val bytes = requireNotNull(group.contentBytes)
            val prior = used[page.request.resource] ?: 0L
            if (bytes > NATIVE_PROVIDER_BODY_BYTES || bytes > limit - prior) {
                group.copy(status = "error", contentJson = null, errorCode = "response_budget_exceeded")
            } else {
                used[page.request.resource] = prior + bytes
                group
            }
        }
    }).also { admitted ->
        if (page.rowCounts != null && admitted.groups == page.groups) admitted.rowCounts = page.rowCounts
    }
}

private const val MAX_ACTIVE_STREAMS = 8
private const val MAX_ACTIVE_METADATA = 2

/** A session shares its capacity between lists. Keep the per-list queues below too,
 * so a long list cannot enqueue every waiting provider ahead of a new Play request. */
internal class NativeProviderAdmission {
    private val streams = Semaphore(MAX_ACTIVE_STREAMS)
    private val metadata = Semaphore(MAX_ACTIVE_METADATA)

    private val backgroundStreams = Semaphore(MAX_ACTIVE_STREAMS - 1)
    private val backgroundMetadata = Semaphore(MAX_ACTIVE_METADATA - 1)

    suspend fun <T> run(resource: VortxResourceRequest.Resource, background: Boolean, load: suspend (Permit) -> T): T {
        val isStream = resource == VortxResourceRequest.Resource.STREAM
        val slots = if (isStream) streams else metadata
        val preparation = if (!background) null else if (isStream) backgroundStreams else backgroundMetadata
        // A prepared episode or download cannot take the last place from an explicit Play.
        preparation?.acquire()
        try { slots.acquire() } catch (e: Throwable) {
            preparation?.release()
            throw e
        }
        val permit = Permit {
            slots.release()
            preparation?.release()
        }
        return try { load(permit) } finally { permit.releaseIfUnused() }
    }

    class Permit(private val release: () -> Unit) {
        // Transferred synchronously on the caller before the worker is submitted.
        // A cancelled coroutine can return while its native call is still running.
        private var claimed = false
        fun transfer(): () -> Unit {
            check(!claimed)
            claimed = true
            return release
        }
        fun releaseIfUnused() { if (!claimed) release() }
    }
}

// A slow first read may still be the one that works. Ask this installation
// once more without cancelling the first or issuing another catalogue request.
// Both reads go through normal admission. Only one result can enter the batch.
private suspend fun readWatchedEpisode(
    read: suspend () -> Result<VortxResourceSnapshot>,
): Result<VortxResourceSnapshot> {
    var empty: Result<VortxResourceSnapshot>? = null
    val answer = withTimeoutOrNull(NextEpisodePreloadPolicy.WANTED_ADDON_ATTEMPT_TIMEOUT_MS) {
        val first = async(start = CoroutineStart.UNDISPATCHED) { read() }
        val early = withTimeoutOrNull(NextEpisodePreloadPolicy.WANTED_ADDON_ATTEMPT_TIMEOUT_MS / 2) { first.await() }
        if (early != null) {
            // Keep the original 50 s deadline. Give a restarting provider time to recover
            // without retaining a network slot or replaying a refusal or an empty list.
            var reply: Result<VortxResourceSnapshot> = early
            for (backoff in longArrayOf(1_000L, 3_000L, 6_000L)) {
                val group = reply.getOrNull()?.groups?.singleOrNull()
                val transient = group?.status == "error" && (group.errorCode == "network" ||
                    group.errorCode == "http" && group.httpStatus in 500..599) ||
                    group?.status == "timeout" || reply.exceptionOrNull() is java.io.IOException
                if (!transient) break
                delay(backoff)
                reply = read()
            }
            return@withTimeoutOrNull reply
        }
        val second = async { read() }
        val answered = select {
            first.onAwait { first }
            second.onAwait { second }
        }
        val other = if (answered === first) second else first
        val reply = answered.await()
        val page = reply.getOrNull()
        // An empty list can settle this installation, but must not cancel its other running read.
        if (page?.singleEmptyStream == true) empty = reply
        if (page?.groups?.singleOrNull()?.status == "ready" && !page.singleEmptyStream) {
            other.cancel()
            reply
        } else other.await()
    }
    if (answer?.getOrNull()?.groups?.singleOrNull()?.status == "ready") return answer
    return empty ?: answer ?: Result.failure(IllegalStateException("Watched add-on did not respond"))
}

/** Ten independent host calls at most: eight streams and two metadata, admitted in registry order by default.
 * Eight stream slots keep one or two slow add-ons from holding every later add-on's first answer behind them.
 * Queue time is NOT request time. Settlements are serialized and receipts remain in registry order. Only
 * admitted content is retained.
 */
internal suspend fun collectNativeProviderBatch(
    legs: List<NativeProviderLeg>,
    load: suspend (NativeProviderLeg) -> VortxResourceSnapshot,
    remainingPeerMs: (() -> Long?)? = null,
    advanceStream: VortxResourceAddon? = null,
    onUpdate: suspend (NativeProviderUpdate) -> Unit,
) = coroutineScope {
    if (legs.isEmpty()) { onUpdate(NativeProviderUpdate(emptyList(), 0, 0)); return@coroutineScope }
    val streams = Semaphore(MAX_ACTIVE_STREAMS)
    val metadata = Semaphore(MAX_ACTIVE_METADATA)
    val settled = Channel<Pair<Int, Result<VortxResourceSnapshot>>>(capacity = 2)
    val pages = MutableList<VortxResourceSnapshot?>(legs.size) { null }
    val budget = NativeProviderResultBudget()
    val settledByResource = mutableMapOf<VortxResourceRequest.Resource, Int>()
    // A detail-only request keeps the same two active slots, but defers its next queued start
    // until the consumer has decided whether the last receipt is already usable.
    if (remainingPeerMs != null) require(legs.all { it.request.resource == VortxResourceRequest.Resource.META })
    suspend fun read(leg: NativeProviderLeg): Result<VortxResourceSnapshot> {
        val permits = if (leg.request.resource == VortxResourceRequest.Resource.STREAM) streams else metadata
        return try { Result.success(leg.read(permits, load)) }
        catch (error: CancellationException) {
            // Parent/collector retirement cancels this child too, but must not replace a Flow.first
            // abort with a new parent cancellation. An independently cancelled peer settles as failure.
            currentCoroutineContext().ensureActive()
            Result.failure(error)
        }
        catch (error: Exception) { Result.failure(error) }
        catch (error: LinkageError) { Result.failure(error) }
    }
    // Next can admit one exact stream first. Keep every receipt at its original registry
    // index and leave metadata, other streams, and the shared session limits untouched.
    val advance = advanceStream?.let { addon ->
        legs.indices.singleOrNull { i ->
            val leg = legs[i]
            leg.addon === addon && leg.request.resource == VortxResourceRequest.Resource.STREAM && (leg.request.type == "series" || leg.watchedEpisode && leg.request.type == "movie")
        }
    }
    val watched = advance?.takeIf { legs[it].watchedEpisode }
    var waitingForWatched = watched != null
    // Take a slot or a FIFO place before starting the next leg, even on a concurrent dispatcher.
    fun start(index: Int) = launch(start = CoroutineStart.UNDISPATCHED) {
        val leg = legs[index]
        val result = if (index == watched) readWatchedEpisode { read(leg) } else read(leg)
        settled.send(index to result)
    }
    val firstStream = if (advance == null) -1 else legs.indexOfFirst { it.request.resource == VortxResourceRequest.Resource.STREAM }
    val initial = if (remainingPeerMs == null) legs.size else minOf(2, legs.size)
    val jobs = ArrayList<Job>(initial)
    for (index in 0 until initial) {
        if (advance != null && index == firstStream) jobs += start(advance)
        if (index != advance) jobs += start(index)
    }
    try {
        // Source lookup can queue many replies while the last list is being bound and ranked.
        // Keep the first receipt and first stream immediate. Combine only already waiting peers,
        // with no timer and no change to single-resource or metadata grace-period callbacks.
        val mixed = legs.any { it.request.resource == VortxResourceRequest.Resource.STREAM } &&
            legs.any { it.request.resource == VortxResourceRequest.Resource.META }
        var completed = 0
        while (completed < legs.size) {
            val wait = remainingPeerMs?.invoke()
            if (wait != null && (wait <= 0 || completed == jobs.size)) break
            if (completed > 0 && wait == null && jobs.size < legs.size) jobs += start(jobs.size)
            var reply = if (wait == null) settled.receive()
                else withTimeoutOrNull(wait) { settled.receive() } ?: break
            val limit = completed + if (mixed && completed > 0) MAX_ACTIVE_STREAMS else 1
            while (true) {
                val (index, result) = reply
                if (index == watched) waitingForWatched = false
                result.getOrNull()?.let { page ->
                legs[index].accept(page)
                pages[index] = budget.admit(page)
            }
                val resource = legs[index].request.resource
                val count = (settledByResource[resource] ?: 0) + 1
                settledByResource[resource] = count
                completed++
                if (completed >= limit || resource == VortxResourceRequest.Resource.STREAM && count == 1) break
                reply = settled.tryReceive().getOrNull() ?: break
            }
            onUpdate(NativeProviderUpdate(pages.filterNotNull(), completed, legs.size, settledByResource.toMap(), waitingForWatched))
        }
    } finally { jobs.forEach { it.cancel() }; settled.close() }
}
