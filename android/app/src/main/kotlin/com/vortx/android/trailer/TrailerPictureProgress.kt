package com.vortx.android.trailer

/**
 * One instance per trailer load. Media3 reports rendered buffers, mpv reports the active video clock.
 * Neither an audio clock nor a ready callback alone proves the picture is moving.
 */
internal class TrailerPictureProgress(private val preview: Boolean) {
    enum class Action { WAIT, MOVING, RECOVER, STOP }

    private var lastAt: Long? = null
    private var lastClock = 0L
    private var lastPicture: Long? = null
    private var startedAt = 0L
    private var movedAt: Long? = null
    private var movedClock = 0L
    private var waitingForBuffer = false
    private var attempted = false
    private var finished = false
    var resumeMs = 0L
        private set

    /** A pause or seek breaks continuity. Only a new trailer gets another recovery attempt. */
    fun interrupted() {
        lastAt = null
        lastPicture = null
        movedAt = null
    }

    fun sample(
        nowMs: Long,
        clockMs: Long,
        picture: Long?,
        buffering: Boolean = false,
        picturePositionMs: Long = clockMs,
    ): Action {
        if (finished) return Action.WAIT
        if (!preview && (buffering || picture == null || clockMs < 0 || picturePositionMs < 0)) {
            interrupted()
            return Action.WAIT
        }
        val previousAt = lastAt
        val previousClock = lastClock
        val previousPicture = lastPicture
        lastAt = nowMs
        lastClock = clockMs
        lastPicture = picture
        if (previousAt == null || nowMs - previousAt !in 1L..2_000L ||
            clockMs - previousClock !in 0L..3_000L || (picture != null && previousPicture != null && picture < previousPicture)
        ) {
            startedAt = nowMs
            movedClock = clockMs
            movedAt = null
            return Action.WAIT
        }
        if (!buffering && picture != null && previousPicture != null && picture > previousPicture &&
            clockMs > previousClock && picturePositionMs > 0) {
            movedAt = nowMs
            waitingForBuffer = false
            movedClock = clockMs
            resumeMs = picturePositionMs
            return Action.MOVING
        }
        val moved = movedAt
        if (preview) {
            // The ready callback can precede the first moving picture after a cache wait.
            // Keep its original deadline until a frame advances, even if the counter disappears.
            if (buffering) waitingForBuffer = true
            if (moved == null && nowMs - startedAt < 15_000L) return Action.WAIT
            if (moved != null && nowMs - moved < (if (waitingForBuffer) 6_000L else 2_000L)) return Action.WAIT
        } else {
            if (moved == null && !attempted) return Action.WAIT
            if (nowMs - (moved ?: startedAt) < 6_000L || clockMs - movedClock < 3_000L) return Action.WAIT
            if (!attempted) {
                attempted = true
                interrupted()
                return Action.RECOVER
            }
        }
        finished = true
        return Action.STOP
    }
}
