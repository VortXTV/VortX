package com.vortx.android.player.mpv

import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// Resolved streams and offline files both carry a PlaybackContext. Only observe HTTP playback,
// including an owned streaming-server route. Downloads and leased sources remain independent.
internal fun Playable.isVideoStartupProbeSource(): Boolean =
    !isTrailer && !isLive && !isDolbyVision && playbackLease == null && downloadedPlaybackAdmission == null &&
        (url.startsWith("https://", ignoreCase = true) || url.startsWith("http://", ignoreCase = true))

/**
 * One opt-in observation after FILE_LOADED. A missing restart can mean audio, input or video.
 * Before the first decoded frame even hwdec-current can be unavailable. Never infer the active
 * decoder or request a retry. The deadline cannot depend on a synchronous native read returning.
 */
internal class MpvVideoStartupProbe(
    private val scope: CoroutineScope,
    private val current: (Long) -> PlayerState?,
    private val report: (String) -> Unit,
) {
    private var token: Long? = null
    private var pending: Job? = null
    private var hardware = true
    private var waitingForCache = false
    private var h264 = false
    private var audioReconfig = false
    private var videoReconfig = false

    private fun eligible(generation: Long): Boolean {
        val state = current(generation) ?: return false
        return hardware && !waitingForCache && !state.isPaused && !state.hasError && !state.hasEnded &&
            state.engineFallbackReason == null && state.startupEvidence == PlaybackStartupEvidence.AWAITING &&
            state.positionMs == 0L && !state.seekPending && state.seekRevision == state.seekLoad
    }

    @Synchronized fun loaded(generation: Long) {
        if (token == generation) return
        retire()
        token = generation
        if (!eligible(generation)) return
        h264 = false
        audioReconfig = false
        videoReconfig = false
        pending = scope.launch {
            delay(WINDOW_MS)
            synchronized(this@MpvVideoStartupProbe) {
                if (token != generation || pending == null) return@synchronized
                pending = null
                if (eligible(generation)) {
                    val video = if (h264) "h264" else "unobserved"
                    report("startup token=$generation windowMs=$WINDOW_MS restart=unobserved video=$video " +
                        "hwdecRequested=${MpvConfig.HWDEC} videoReconfig=$videoReconfig audioReconfig=$audioReconfig")
                }
            }
        }
    }

    @Synchronized fun tracks(generation: Long, selectedH264: Boolean) {
        if (token != generation || pending == null) return
        if (selectedH264) h264 = true else retire()
    }

    @Synchronized fun event(id: Int) {
        if (pending == null) return
        when (id) {
            MPVLib.Event.AUDIO_RECONFIG -> audioReconfig = true
            MPVLib.Event.VIDEO_RECONFIG -> videoReconfig = true
            MPVLib.Event.SEEK, MPVLib.Event.PLAYBACK_RESTART, MPVLib.Event.QUEUE_OVERFLOW,
            MPVLib.Event.SHUTDOWN -> retire()
        }
    }

    @Synchronized fun cachePaused(value: Boolean) {
        waitingForCache = value
        if (value) retire()
    }

    @Synchronized fun hardwareRequested(value: Boolean) {
        hardware = value
        retire()
    }

    @Synchronized fun retire() {
        pending?.cancel()
        pending = null
    }

    private companion object { const val WINDOW_MS = 4_000L }
}
