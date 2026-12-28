package com.vortx.android.player.mpv

/** Caller owns subtitleGenerationGate. Native events arrive in FIFO order. */
internal class MpvMetadataLoadIdentity {
    @ConsistentCopyVisibility
    data class Read internal constructor(val generation: Long, val entryID: Long)
    private var generation: Long? = null
    private var expected: Long? = null
    private var clockEntryID: Long? = null
    private var pendingClockStart: Long? = null
    private var started: Long? = null
    private var loaded: Long? = null
    private var uncertain = false
    private var clockUncertain = false

    fun begin(generation: Long) {
        this.generation = generation
        expected = null; expectClock(null); started = null; loaded = null; uncertain = false
        clockUncertain = false
    }

    fun commandReturned(generation: Long, entryID: Long?, clockFallback: Long? = null) {
        if (this.generation != generation) return
        expected = entryID?.takeIf { it >= 0L }
        expectClock(expected ?: clockFallback?.takeIf { it >= 0L })
    }

    private fun expectClock(entryID: Long?) {
        clockEntryID = entryID
        pendingClockStart = entryID?.takeUnless { it == started }
    }

    // Duration can arrive before FILE_LOADED. Only the matching START_FILE opens the clock.
    // A replacement playlist entry can rescue a missing command result for the clock alone.
    fun acceptsClock(generation: Long, playingEntryID: () -> Long? = { null }): Boolean {
        if (this.generation != generation) return false
        val id = clockEntryID ?: return false
        if (clockUncertain) {
            // Overflow may have lost START_FILE. Only a fresh native read restores the clock.
            // Metadata stays uncertain for this generation, even after another FILE_LOADED.
            if (playingEntryID() != id) return false
            clockUncertain = false
            pendingClockStart = null
            started = id
        }
        return started == id
    }

    fun started(entryID: Long) {
        started = entryID.takeIf { generation != null && it >= 0L }
        loaded = null
        if (started != null && started == pendingClockStart) {
            pendingClockStart = null
            // After overflow, an untyped END_FILE can belong to the old load. Only a never-started
            // replacement can be reconsidered, and it still needs a fresh native check.
            if (clockEntryID == null) {
                clockEntryID = started
                clockUncertain = true
            }
        }
    }

    fun loaded() { loaded = started }
    fun redirected(parentID: Long, firstID: Long, count: Int) {
        if (parentID != clockEntryID || (!clockUncertain && parentID != started)) return
        val needsNativeCheck = clockUncertain
        ended()
        // The first inserted entry continues this load. Never admit an arbitrary next playlist
        // item or transfer metadata authority to a redirect, even on a second hop.
        expectClock(firstID.takeIf {
            count > 0 && it >= 0 && it != parentID && it <= Long.MAX_VALUE - (count - 1L)
        })
        // A typed redirect survives a lost START_FILE, but cannot itself restore a lost clock.
        clockUncertain = needsNativeCheck
    }

    fun ended() {
        if (clockUncertain || (started != null && started == clockEntryID)) {
            clockEntryID = null
            expected = null
        }
        clockUncertain = false
        started = null
        loaded = null
    }

    fun queueOverflow() {
        uncertain = true
        clockUncertain = true
        started = null
        loaded = null
    }

    fun retire() { generation = null; expected = null; expectClock(null); ended() }

    // An event can be timed before any native read returns. Metadata still requires the live entry ID.
    fun ownsLoadedEvent(generation: Long): Boolean = !uncertain && this.generation == generation &&
        expected != null && started == expected && loaded == expected

    fun capture(generation: Long, playingEntryID: Long?): Read? {
        val id = expected ?: return null
        if (!ownsLoadedEvent(generation) || playingEntryID != id) return null
        return Read(generation, id)
    }

    fun accepts(read: Read, generation: Long, playingEntryID: Long?): Boolean =
        capture(generation, playingEntryID) == read
}
