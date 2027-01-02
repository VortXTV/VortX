package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.player.isJunkPlayerEof
import com.vortx.android.player.playerEofTailMs
import com.vortx.android.player.observedDurationMs

// A file without a declared length can report the timestamp of the last packet
// read so far. Keep the estimate for resume only until the file end is measured.
// Owned by one load under the same gate as the clock and the file-end witness.
internal class MpvDurationEvidence {
    private var firstMs = 0L
    private var toleranceMs = 1_000L
    var missingTail = false
        private set
    private var inputSize = 0L
    private var noHeader = false
    var readAllBytes = false
        private set

    fun noDeclaredLength() {
        if (firstMs == 0L) noHeader = true
    }

    val awaitingBytes: Boolean get() = inputSize > 0L && !readAllBytes

    fun opened(size: Long?) {
        if (size != null && size > 0L) {
            inputSize = size
            missingTail = true
        }
    }

    fun readTo(position: Long?) {
        if (position != null && inputSize > 0L && position in (inputSize - inputSize / 1_000L)..inputSize) {
            missingTail = false
            if (position == inputSize) readAllBytes = true
        }
    }

    // A resume can deliver time-pos before the first duration event. A length read
    // from the loaded file is independent of the playback position in that case.
    fun loadedDuration(sampleMs: Long) {
        // A headerless file can already report seconds of read-ahead at FILE_LOADED.
        // Retain that first sample so a later jump to a severed stream's tail stays provisional.
        if (sampleMs > 0L && firstMs == 0L) observe(sampleMs, 0L)
    }
    var provisionalMs = 0L
        private set

    fun observe(sampleMs: Long, positionMs: Long) {
        if (sampleMs <= 0L) return
        if (noHeader) {
            provisionalMs = sampleMs
            return
        }
        if (firstMs == 0L) {
            firstMs = sampleMs
            // Demuxer read-ahead can correct a finite header well before the last frame.
            // Only widen the tolerance for a long duration known far ahead of playback.
            // Measure every change from that first sample, never from the last correction.
            if (sampleMs >= 600_000L && sampleMs - positionMs >= 60_000L)
                toleranceMs = minOf(10_000L, sampleMs / 50)
            // Sometimes the first positive duration arrives only as the connection ends.
            if (positionMs > 0L && positionMs >= sampleMs - playerEofTailMs(sampleMs)) provisionalMs = sampleMs
        } else if (provisionalMs > 0L || sampleMs - firstMs > toleranceMs) {
            provisionalMs = sampleMs
        }
    }

    fun publishDuration(state: PlayerState, sampleMs: Long, expectedMs: Long, statedMs: Long): PlayerState {
        if ((provisionalMs > 0L || noHeader) && statedMs <= 0L)
            return state.copy(durationMs = maxOf(provisionalMs, expectedMs), durationEstimated = true)
        val length = if (provisionalMs > 0L) statedMs else state.observedDurationMs(sampleMs)
        return state.copy(durationMs = maxOf(length, statedMs), durationEstimated = false)
    }

    // A seek beyond the last packet can discard the demuxer before SEEK is delivered.
    // Leave a short decoding window. Only the ordinary final-byte check can prove EOF.
    fun tailSeekMs(state: PlayerState, target: Long?, cacheAtEnd: () -> Boolean): Long? {
        if (!state.durationEstimated || target == null || target < provisionalMs ||
            provisionalMs < 10_000L || provisionalMs - state.positionMs !in 351L..10_000L ||
            !cacheAtEnd()) return null
        return provisionalMs - 350L
    }

    fun confirmEnd(positionMs: Long, readToEnd: Boolean): Long? {
        val duration = provisionalMs
        if (!readToEnd || duration <= 0L || duration - positionMs !in -1_000L..playerEofTailMs(duration)) return null
        return confirmMeasuredDuration(duration)
    }

    fun confirmMeasuredDuration(duration: Long): Long {
        noHeader = false
        firstMs = duration
        toleranceMs = 1_000L
        provisionalMs = 0L
        return duration
    }
}

// Even if all outstanding checks succeed, an unverified EOF must enter recovery.
/** One short replay can distinguish an outage from an end with no reliable length.
 * Do not accept a second cut if bytes are missing or the renderer never moved. */
internal class MpvEndCheck(private val stoppedMs: Long, val statedMs: Long) {
    val resumeMs = stoppedMs - 2_000L
    var seekRevision: Long? = null

    fun confirms(state: PlayerState, expectedMs: Long, missingTail: Boolean, readAllBytes: Boolean = false): Boolean {
        val landed = state.seekLandingMs ?: return false
        // A repeated network cutoff can land at the same frame twice. A known length on
        // either load still requires the ordinary closing window, even without a byte count.
        val duration = maxOf(statedMs, if (state.durationEstimated) 0L else state.durationMs)
        return !missingTail && state.seekRevision == seekRevision &&
            landed in (resumeMs - 2_000L)..stoppedMs && state.positionMs - landed >= 500L &&
            state.positionMs in resumeMs..(stoppedMs + 2_000L) &&
            (readAllBytes || expectedMs <= 0L || state.positionMs >= expectedMs - expectedMs / 10L) &&
            (duration <= 0L || state.positionMs >= duration - playerEofTailMs(duration))
    }
}

internal fun PlayerState.canPublishMpvEnd(mounted: Playable?): Boolean =
    mounted != null && !mounted.isLive && (!durationEstimated && durationMs > 0L || mounted.isTrailer) &&
        startupEvidence != PlaybackStartupEvidence.AWAITING && (!seekPending || seekTargetMs != null) &&
        !hasEnded && !hasError && !isPaused && engineFallbackReason == null

// A dropped connection can also deliver END_FILE. Retire audio checks only for
// the real tail. A jump uses its target, never the old clock at the other end.
internal fun PlayerState.reachedMpvEnd(mounted: Playable?): Boolean {
    if (mounted == null || !canPublishMpvEnd(mounted)) return false
    val position = if (seekPending) (seekTargetMs ?: return false) else positionMs
    return !isJunkPlayerEof(position, durationMs, mounted)
}

internal enum class MpvAudioOutputHealthAction {
    NONE,
    RETRY_DECODED_STEREO,
    FAIL_SOURCE,
}

/**
 * `FILE_LOADED` is allowed to precede mpv's first usable `track-list` property notification. Until a
 * track list has actually arrived, an empty published track collection means "not known yet", not
 * "this file has no audio". A bounded timeout remains unknown and enters source recovery.
 */
internal enum class MpvAudioTrackListHealthAction {
    PENDING_TRACK_LIST,
    UNAVAILABLE,
    NO_AUDIO_TRACK,
    CHECK_AUDIO_OUTPUT,
}

internal fun mpvAudioTrackListHealthAction(
    trackListObserved: Boolean,
    hasAudioTrack: Boolean,
    timedOut: Boolean,
): MpvAudioTrackListHealthAction = when {
    !trackListObserved && !timedOut -> MpvAudioTrackListHealthAction.PENDING_TRACK_LIST
    !trackListObserved -> MpvAudioTrackListHealthAction.UNAVAILABLE
    !hasAudioTrack -> MpvAudioTrackListHealthAction.NO_AUDIO_TRACK
    else -> MpvAudioTrackListHealthAction.CHECK_AUDIO_OUTPUT
}

/** A late property callback may only rearm health work for the active file generation, once per audio arrival. */
internal fun shouldRearmMpvAudioHealthForTrackList(
    loadedGeneration: Long,
    callbackGeneration: Long,
    trackListPreviouslyObserved: Boolean,
    trackListPreviouslyHadAudio: Boolean,
    hasAudioTrack: Boolean,
): Boolean = loadedGeneration == callbackGeneration && hasAudioTrack &&
    (!trackListPreviouslyObserved || !trackListPreviouslyHadAudio)

/** Teardown owns terminal state once release begins; late coroutine cleanup must not publish into the UI. */
internal fun shouldPublishMpvFailureResolution(released: Boolean): Boolean = !released

/**
 * Decide whether an audio-bearing file has a real output, needs one bounded safe retry, or must be
 * handed to the existing source-failure ladder. A named AO or positive output channel count is proof
 * that mpv opened an output. Advancing video is deliberately not proof of working audio.
 */
internal fun mpvAudioOutputHealthAction(
    hasAudioTrack: Boolean,
    currentAo: String?,
    outputChannelCount: Int?,
    recoveryAttempted: Boolean,
): MpvAudioOutputHealthAction {
    if (!hasAudioTrack) return MpvAudioOutputHealthAction.NONE
    val normalizedAo = currentAo?.trim()?.lowercase()
    val outputOpen = (!normalizedAo.isNullOrEmpty() && normalizedAo != "null") ||
        (outputChannelCount ?: 0) > 0
    if (outputOpen) return MpvAudioOutputHealthAction.NONE
    return if (recoveryAttempted) {
        MpvAudioOutputHealthAction.FAIL_SOURCE
    } else {
        MpvAudioOutputHealthAction.RETRY_DECODED_STEREO
    }
}

/** Clear every silence-prone override before reopening Android's conservative AO chain. */
internal fun safeMpvAudioRecoveryProperties(): List<Pair<String, String>> = listOf(
    "audio-spdif" to "",
    "audio-channels" to "stereo",
    "ao" to MpvConfig.SAFE_AUDIO_OUTPUTS,
    "aid" to "auto",
)

/**
 * Surface-direct hardware decode does not expose a CPU-readable frame and must never enter mpv's
 * synchronous screenshot command. Software and explicit copy-back decoders are readable.
 */
internal fun canSafelyCaptureMpvFrame(hwdecCurrent: String?): Boolean {
    val decoder = hwdecCurrent?.trim()?.lowercase() ?: return false
    return decoder == "no" || decoder.endsWith("-copy")
}
