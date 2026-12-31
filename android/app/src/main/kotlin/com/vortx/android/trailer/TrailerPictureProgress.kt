package com.vortx.android.trailer

import com.vortx.android.model.Playable

/**
 * One instance per trailer load. Media3 reports rendered buffers, mpv reports the active video clock.
 * Neither an audio clock nor a ready callback alone proves the picture is moving.
 */
internal class TrailerPictureProgress(private val preview: Boolean, playable: Playable? = null) {
    private val delivery = if (preview) null else playable?.manualTrailerDelivery()
    private val deniedPicture = RefusedTrack()
    private val deniedSound = RefusedTrack()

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
        deniedPicture.reset()
        deniedSound.reset()
    }

    fun sampleMpv(nowMs: Long, audio: Double?, video: Double?, durationMs: Long): Action {
        fun millis(time: Double?) = time?.takeIf { it.isFinite() && it >= 0.0 }?.let { (it * 1000).toLong() }
        val sound = millis(audio)
        val picture = millis(video)
        val positionMs = maxOf(sound ?: 0L, picture ?: 0L)
        afterRefusal(nowMs, positionMs, durationMs, picture, sound)?.let { return it }
        if (sound == null || picture == null) {
            interrupted()
            return Action.WAIT
        }
        return sample(nowMs, sound, picture, picturePositionMs = picture)
    }

    fun sampleMedia3(
        nowMs: Long, positionMs: Long, durationMs: Long, picture: Long?, sound: Long?, audioSelected: Boolean,
    ): Action {
        afterRefusal(nowMs, positionMs, durationMs, picture, sound, audioSelected)?.let { return it }
        if (!audioSelected) {
            interrupted()
            return Action.WAIT
        }
        return sample(nowMs, positionMs, picture)
    }

    /** A denied future read does not mean the decoder ran dry. Keep playing while that leg
     * advances, and never seek back into the refused delivery to attempt a repair. */
    private fun afterRefusal(
        nowMs: Long, positionMs: Long, durationMs: Long, picture: Long?, sound: Long?,
        audioSelected: Boolean = false,
    ): Action? {
        val track = delivery ?: return null
        if (finished) return Action.WAIT
        val videoDenied = track.pictureRefused()
        val audioDenied = track.soundRefused()
        if (!videoDenied && !audioDenied) return null
        if (durationMs > 0 && durationMs - positionMs <= TRAILER_TAIL_MS) return Action.WAIT
        // Offloaded Media3 audio may have no counters at all. A selected track without
        // counters is unknown until a rendering sample or the loss of that selection.
        val lostPicture = videoDenied && deniedPicture.stalled(nowMs, positionMs, picture)
        val lostSound = audioDenied && (!audioSelected || sound != null || deniedSound.observed) &&
            deniedSound.stalled(nowMs, positionMs, sound)
        if (!lostPicture && !lostSound) return Action.WAIT
        finished = true
        return Action.STOP
    }

    private class RefusedTrack {
        private var lastAt: Long? = null
        private var lastClock = 0L
        private var lastOutput: Long? = null
        private var movedAt = 0L
        private var movedClock = 0L
        var observed = false
            private set

        fun reset() {
            lastAt = null
            observed = false
        }

        fun stalled(nowMs: Long, positionMs: Long, output: Long?): Boolean {
            val at = lastAt
            if (at == null || nowMs - at !in 1L..2_000L || positionMs - lastClock !in 0L..3_000L ||
                output != null && output != lastOutput) {
                movedAt = nowMs
                movedClock = positionMs
            }
            lastAt = nowMs
            lastClock = positionMs
            lastOutput = output
            if (output != null) observed = true
            return nowMs - movedAt >= 6_000L && positionMs - movedClock >= 3_000L
        }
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
