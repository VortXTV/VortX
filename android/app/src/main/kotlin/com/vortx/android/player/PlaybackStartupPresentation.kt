package com.vortx.android.player

/** Rendering receipts and weaker MPV evidence are deliberately distinct. None is inferred from READY. */
enum class PlaybackStartupEvidence {
    UNAVAILABLE, AWAITING, MEDIA3_RENDERED_FIRST_FRAME, SAME_MEDIA_REMOUNT,
    MPV_CONFIGURED_SETTLED_CLOCK, AUDIO_ONLY,
}

/** A cover timeout alone must never start work while the first frame is pending. */
internal val PlaybackStartupEvidence.canPrepareQualityMenu: Boolean
    get() = when (this) {
        PlaybackStartupEvidence.UNAVAILABLE, PlaybackStartupEvidence.AWAITING -> false
        PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, PlaybackStartupEvidence.SAME_MEDIA_REMOUNT,
        PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, PlaybackStartupEvidence.AUDIO_ONLY -> true
    }

/** Once dismissed, a healthy rebuffer/seek cannot rearm the same load. Only an explicit load resets it. */
internal fun settledStartupEvidence(
    current: PlaybackStartupEvidence, accepted: PlaybackStartupEvidence,
): PlaybackStartupEvidence = if (current == PlaybackStartupEvidence.AWAITING &&
    accepted != PlaybackStartupEvidence.AWAITING) accepted else current

/** UI deadline/owner dismissal only: never manufactures a renderer or engine receipt. */
internal class StartupCoverWindow(private val startedAtMs: Long) {
    private var retired = false
    fun pending(nowMs: Long, evidence: PlaybackStartupEvidence, ownerCurrent: Boolean,
        allowed: Boolean = true): Boolean {
        if (!allowed || !ownerCurrent || evidence != PlaybackStartupEvidence.AWAITING ||
            nowMs < startedAtMs || nowMs - startedAtMs >= TIMEOUT_MS) retired = true
        return !retired
    }
    companion object { const val TIMEOUT_MS = 12_000L }
}

/** At most sixty reads at five per second per foreground attempt. A seek never replenishes them. */
internal class StartupSampleBudget {
    private var previousAtMs: Long? = null
    private var remaining = 60
    var intervalMs: Long = 0L
        private set

    fun resumeForeground() {
        previousAtMs = null
        intervalMs = 0L
        remaining = 60
    }

    fun take(nowMs: Long, playing: Boolean = true, background: Boolean = false): Boolean {
        if (background || !playing || remaining == 0) return false
        val previous = previousAtMs
        if (previous != null && nowMs - previous < 200L) return false
        intervalMs = if (previous == null) 0L else nowMs - previous
        previousAtMs = nowMs
        remaining -= 1
        return true
    }
}

/** Fresh native facts only, read under one admitted loaded-entry witness. Not pixel visibility. */
internal data class MpvStartupSample(
    val clockSeconds: Double,
    val audioClockSeconds: Double?,
    val hasVideoTracks: Boolean,
    val selectedVideo: Boolean,
    val selectedAudio: Boolean,
    val videoWidth: Int,
    val videoHeight: Int,
    val seeking: Boolean,
    val cachePaused: Boolean,
)

internal fun mpvStartupEvidence(
    previous: MpvStartupSample?, current: MpvStartupSample, intervalMs: Long,
): PlaybackStartupEvidence? {
    // A silent cache gap needs a fresh pair. Allow up to 4x playback and clock quantisation,
    // never the jump from the opening timestamp to the deferred resume seek.
    if (intervalMs !in 200L..2_000L) return null
    val maxAdvance = intervalMs * 0.004 + 0.25
    if (previous == null || previous.seeking || previous.cachePaused || current.seeking || current.cachePaused ||
        !current.clockSeconds.isFinite() || current.clockSeconds < 0.0 ||
        !previous.clockSeconds.isFinite() || previous.clockSeconds < 0.0 ||
        current.clockSeconds <= previous.clockSeconds || current.clockSeconds - previous.clockSeconds > maxAdvance) return null
    if (previous.hasVideoTracks && previous.selectedVideo && previous.videoWidth > 0 && previous.videoHeight > 0 &&
        current.hasVideoTracks && current.selectedVideo && current.videoWidth > 0 && current.videoHeight > 0)
        return PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK
    val priorAudio = previous.audioClockSeconds
    val audio = current.audioClockSeconds
    return if (!current.hasVideoTracks && !previous.hasVideoTracks && previous.selectedAudio && current.selectedAudio &&
        priorAudio != null && audio != null && priorAudio.isFinite() && audio.isFinite() &&
        priorAudio >= 0.0 && audio > priorAudio && audio - priorAudio <= maxAdvance) PlaybackStartupEvidence.AUDIO_ONLY else null
}

/** Production choke point for fresh native reads. The caller supplies its existing identity gate. */
internal fun <R : Any, S : Any> withAdmittedStartupRead(
    read: R?, accepts: (R) -> Boolean, sample: () -> S?,
): S? {
    if (read == null || !accepts(read)) return null
    val fresh = sample() ?: return null
    return fresh.takeIf { accepts(read) }
}
