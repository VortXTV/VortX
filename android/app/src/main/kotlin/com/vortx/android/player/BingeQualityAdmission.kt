package com.vortx.android.player

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SeriesSourceSticky
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** The advertised quality class and the previous picture's measured height are independent lower bounds. */
internal object BingeQualityAdmission {
    /** The error overlay's reason once a rejected pick has no qualifying hop left. */
    const val BELOW_FLOOR_MESSAGE = "The picture did not meet the previous quality or could not be verified. Pick another source to keep watching."

    fun rejects(
        width: Int,
        height: Int,
        floor: Int?,
        automatic: Boolean,
        isLive: Boolean,
        isTrailer: Boolean,
        measuredHeight: Int? = null,
    ): Boolean {
        if (!automatic || isLive || isTrailer) return false
        val classFloor = if (floor == 4000) 2160 else floor
        if (measuredHeight != null) {
            if (measuredHeight <= 0 || width <= 0 || height <= 0) return true
            if (height < measuredHeight) {
                // Already cropped releases can differ by a few padding lines between episodes.
                // Require a matching decoded width rung, never just a label or the class grace below.
                val rung = widthRung(width)
                if (rung != classFloor || measuredHeight >= rung || height < rung * 2 / 3 ||
                    measuredHeight - height > minOf(16, measuredHeight / 100)) return true
            }
        }
        if (classFloor == null || classFloor <= 0) return false
        if (width <= 0 || height <= 0) return true
        val lines = decodedResolutionClass(width, height)
        // A few percent of crop (1916x796, 1276x534) still reaches its full rung.
        return lines.toLong() * 105 / 100 < classFloor
    }

    /**
     * The larger of the height and the width's rung: 1920x800 scope and 1440x1080 4:3 are both 1080. Width maps only
     * to the 2160, 1080 and 720 rungs, never 1440, so a 2560x1080 ultrawide stays a 1080p release and cannot lift
     * the floor above its own next episode.
     */
    fun decodedResolutionClass(width: Int, height: Int): Int = maxOf(height, widthRung(width))

    private fun widthRung(width: Int): Int = when {
        width >= 3200 -> 2160
        width >= 1800 -> 1080
        width >= 1200 -> 720
        else -> 0
    }

    /** The resolution rungs the ranker's one-tier-drop cap uses: 2160 is 4, 1440 and 1080 are 3, 720 is 2, 480 is 1. */
    fun qualityStep(lines: Int): Int = StreamRanking.resolutionTierStep(lines)

    /** "1920x1080" from the engine-agnostic playbackStats "Resolution" entry both engines publish; null when unknown. */
    fun decodedSize(stats: List<Pair<String, String>>): Pair<Int, Int>? {
        val value = stats.firstOrNull { it.first == "Resolution" }?.second ?: return null
        val width = value.substringBefore('x', "").trim().toIntOrNull() ?: return null
        val height = value.substringAfter('x', "").trim().toIntOrNull() ?: return null
        return if (width > 0 && height > 0) width to height else null
    }

    /** The engine's decoded size, read where the engine says its reads belong; a failed read is unknown. */
    suspend fun readDecodedSize(engine: PlayerEngine): Pair<Int, Int>? {
        val dispatcher = engine.decodedSizeDispatcher
        val read = { runCatching { engine.decodedVideoSize() }.getOrNull() }
        return if (dispatcher == null) read() else withContext(dispatcher) { read() }
    }

    /** Only a rendered picture is first-frame evidence; audio-only and remounts carry no decoded size to judge. */
    fun rendersPicture(evidence: PlaybackStartupEvidence): Boolean =
        evidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME ||
            evidence == PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK

    /** A moving clock or EOF without picture evidence must not leave a recovery waiting forever.
     * The regular playback watchdog still owns a stalled transport, and the engine owns errors. */
    suspend fun missingPicture(engine: PlayerEngine, evidence: PlaybackStartupEvidence, timeoutMs: Long): Boolean {
        val initial = engine.state.value.positionMs
        fun settled(state: PlayerState) = state.hasEnded || state.hasError || state.startupEvidence != evidence
        val state = withTimeoutOrNull(timeoutMs) { engine.state.first { settled(it) } }
            ?: engine.state.first { settled(it) || (!it.isPaused && !it.isBuffering && it.positionMs != initial) }
        return !state.hasError && state.startupEvidence == evidence
    }

    /** Recheck the release and transport within the host's already admitted installation and file set. */
    fun alternate(current: StreamSource?, options: List<StreamSource>, floor: Int, currentIsPeerToPeer: Boolean): StreamSource? {
        if (current == null) return null
        val preference = SeriesSourceSticky.Preference(current.addon, current.bingeGroup, floor)
        return options.firstOrNull { option ->
            !playerSourceIsCurrent(option, current) &&
                current.sameAutomaticRelease(option) &&
                StreamRanking.meetsQualityFloor(option, floor) &&
                StreamRanking.admitsBingeSource(option, preference, keepInstantSource = !currentIsPeerToPeer)
        }
    }
}

/** Allow the engine three seconds to supply the size of the rendered frame. */
private const val BINGE_QUALITY_SIZE_POLLS = 10
private const val BINGE_QUALITY_SIZE_POLL_MS = 300L
private const val BINGE_QUALITY_REFRESH_MS = 3_000L

internal fun Playable.needsDecodedAdmission(): Boolean =
    !userForcedSource && !isLive && !isTrailer && (bingeMeasuredHeight != null || (bingeQualityFloor ?: 0) > 0)

/** Track changes on accepted movies and episodes. A rejected automatic pick may hop only once. */
@Composable
internal fun BingeQualityAdmissionEffect(
    sessionKey: Any,
    outerSessionId: Long,
    playable: Playable,
    engine: PlayerEngine,
    startupEvidence: PlaybackStartupEvidence,
    exitRequested: Boolean,
    onAccepted: (Playable, Int, Int) -> Unit,
    onRejected: () -> Unit,
    hop: (floor: Int) -> Boolean,
) {
    val latch = remember(outerSessionId, playable.watchPartyVideoId ?: playable.mediaRef) { mutableStateOf(false) }
    val currentHop = rememberUpdatedState(hop)
    val accepted = rememberUpdatedState(onAccepted)
    val rejected = rememberUpdatedState(onRejected)
    LaunchedEffect(sessionKey, engine, startupEvidence, exitRequested) {
        val floor = playable.bingeQualityFloor
        val measured = playable.bingeMeasuredHeight
        if (playable.isLive || playable.isTrailer || exitRequested) return@LaunchedEffect
        val picture = BingeQualityAdmission.rendersPicture(startupEvidence)
        if (!picture && !playable.needsDecodedAdmission()) return@LaunchedEffect
        if ((startupEvidence == PlaybackStartupEvidence.AWAITING || startupEvidence == PlaybackStartupEvidence.UNAVAILABLE) &&
            !BingeQualityAdmission.missingPicture(engine, startupEvidence, StartupCoverWindow.TIMEOUT_MS)) return@LaunchedEffect
        val canMeasure = picture || startupEvidence == PlaybackStartupEvidence.SAME_MEDIA_REMOUNT
        var lastAccepted: Pair<Int, Int>? = null
        var attempts = 0
        while (true) {
            val size = if (canMeasure) BingeQualityAdmission.readDecodedSize(engine) else null
            currentCoroutineContext().ensureActive()
            val state = engine.state.value
            if (state.hasError || state.startupEvidence != startupEvidence) return@LaunchedEffect
            if (canMeasure && size == null && ++attempts < BINGE_QUALITY_SIZE_POLLS) {
                delay(BINGE_QUALITY_SIZE_POLL_MS)
                continue
            }
            val (width, height) = size ?: (0 to 0)
            if (BingeQualityAdmission.rejects(width, height, floor, automatic = !playable.userForcedSource,
                    isLive = playable.isLive, isTrailer = playable.isTrailer, measuredHeight = measured)) {
                rejected.value()
                if (latch.value) return@LaunchedEffect
                latch.value = true
                val hopped = currentHop.value(floor ?: measured ?: return@LaunchedEffect)
                DiagnosticsLog.log("binge", "decoded size rejected height=$height floor=$floor hop=$hopped")
                return@LaunchedEffect
            }
            if (size != null && size != lastAccepted) {
                accepted.value(playable, width, height)
                lastAccepted = size
            }
            attempts = 0
            delay(BINGE_QUALITY_REFRESH_MS)
        }
    }
}
