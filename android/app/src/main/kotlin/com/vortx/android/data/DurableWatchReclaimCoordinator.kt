package com.vortx.android.data

import com.vortx.android.downloads.WatchedDownloadReclaimRequest
import com.vortx.android.model.PlaybackContext

/**
 * One local-play cleanup latch. It intentionally accepts facts in either order, but invokes [verifyAndReclaim]
 * exactly once only after it has an exact committed-watch receipt and the player reports its resources
 * are no longer held. Every current-state check happens at that final boundary, not at play launch.
 */
internal class DurableWatchReclaimCoordinator(
    private val request: WatchedDownloadReclaimRequest,
    private val capturedOwner: ContinueWatchingOwner,
    private val verifyAndReclaim: (DurableWatchedPlaybackReceipt, WatchedDownloadReclaimRequest) -> Boolean,
) {
    private val lock = Any()
    private var durableWatch: DurableWatchedPlaybackReceipt? = null
    private var resourcesReleased = false
    private var flushed = false

    fun onDurableWatch(receipt: DurableWatchedPlaybackReceipt) = synchronized(lock) {
        if (receipt.owner != capturedOwner || !request.matches(receipt.context)) return@synchronized
        durableWatch = receipt
        flushIfReady()
    }

    fun onResourcesReleased() = synchronized(lock) {
        resourcesReleased = true
        flushIfReady()
    }

    private fun flushIfReady() {
        val receipt = durableWatch ?: return
        if (!resourcesReleased || flushed) return
        flushed = true
        verifyAndReclaim(receipt, request)
    }
}

private fun WatchedDownloadReclaimRequest.matches(context: PlaybackContext): Boolean =
    context.owner == owner &&
        context.contentId == contentId &&
        context.videoId == videoId &&
        context.type == type &&
        context.title == title &&
        context.season == season &&
        context.episode == episode

/**
 * Counts every decoder and lease installed during one outer player mount. A source or episode
 * replacement may dispose an old holder before it constructs a new one, so its request callback is
 * retained as an immutable generation registration and is released only after the *outer* player has
 * gone away and every holder from every replacement has finished. This deliberately trades immediate
 * deletion after a replacement for proof that no current holder can still reference the local file.
 */
internal class PlayerResourceReleaseGate {
    private val lock = Any()
    private var boundDecoders = 0
    private var pendingConstructions = 0
    private var boundLeases = 0
    private var sessionDisposed = false
    private var fired = false
    private val releaseCallbacks = LinkedHashMap<Any, () -> Unit>()
    private var parked: ParkedDecoder? = null
    private val downloadReaders = mutableMapOf<String, AutoCloseable>()

    /** Keep local playback (including private playback) protected across engine changes. */
    fun retainDownload(id: String): Boolean = synchronized(lock) {
        if (fired || sessionDisposed) return@synchronized false
        if (id !in downloadReaders) {
            downloadReaders[id] = com.vortx.android.downloads.DownloadReaders.acquire(id) ?: return@synchronized false
        }
        true
    }

    /** A bound decoder handed from one generation of this mount to the next (the next episode's prefetch carry). */
    private class ParkedDecoder(val generation: Any, val decoder: Any, val release: () -> Unit)

    /** Captures the callback once for this exact source/episode generation; it is never updated. */
    fun registerReleaseCallback(generation: Any, onReleased: () -> Unit) = synchronized(lock) {
        releaseCallbacks.putIfAbsent(generation, onReleased)
    }

    /** Called on main BEFORE dispatch/factory; a disposed mount cannot start a new decoder. */
    fun beginConstruction(): Boolean = synchronized(lock) {
        if (sessionDisposed || fired) false else {
            pendingConstructions += 1
            true
        }
    }
    fun endConstruction() = synchronized(lock) {
        check(pendingConstructions > 0) { "Player construction closed without admission" }
        pendingConstructions -= 1
        releaseIfReady()
    }
    /** Count before publishing a holder; delayed constructors remain protected by their reservation. */
    fun decoderBound(): Boolean = synchronized(lock) {
        if (fired) false else {
            boundDecoders += 1
            true
        }
    }
    fun decoderReleased() = synchronized(lock) {
        if (boundDecoders > 0) boundDecoders -= 1
        releaseIfReady()
    }
    fun leaseBound() = synchronized(lock) { boundLeases += 1 }
    fun leaseReleased() = synchronized(lock) {
        if (boundLeases > 0) boundLeases -= 1
        releaseIfReady()
    }
    fun sessionDisposed() {
        val unclaimed = synchronized(lock) {
            sessionDisposed = true
            parked.also { parked = null }
        }
        // A carry nobody claimed leaves with the mount; the decoder is released outside the gate's lock.
        unclaimed?.release?.invoke()
        synchronized(lock) {
            if (unclaimed != null && boundDecoders > 0) boundDecoders -= 1
            releaseIfReady()
        }
    }

    /**
     * Parks a bound decoder for exactly [generation]: it stays counted as bound, [claimParked] hands it to that
     * generation once, and a mount that goes away first releases it. Parking over an older decoder, or on a
     * mount already gone, releases at once, so no parked decoder outlives the mount.
     */
    fun park(generation: Any, decoder: Any, release: () -> Unit) {
        val dropped = synchronized(lock) {
            if (sessionDisposed || fired) ParkedDecoder(generation, decoder, release)
            else parked.also { parked = ParkedDecoder(generation, decoder, release) }
        }
        dropped?.let { releaseParked(it) }
    }

    /** The decoder parked for [generation], or null. One parked for another generation is released here. */
    fun claimParked(generation: Any): Any? {
        val taken = synchronized(lock) { parked.also { parked = null } } ?: return null
        if (taken.generation == generation) return taken.decoder
        releaseParked(taken)
        return null
    }

    private fun releaseParked(dropped: ParkedDecoder) {
        dropped.release()
        decoderReleased()
    }

    private fun releaseIfReady() {
        if (!fired && sessionDisposed && boundLeases == 0 && boundDecoders == 0 && pendingConstructions == 0) {
            fired = true
            downloadReaders.values.forEach { it.close() }
            downloadReaders.clear()
            releaseCallbacks.values.forEach { it() }
        }
    }
}
