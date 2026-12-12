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
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/**
 * The decoded-size check of an automatic binge pick at its first frame. A release label is only a claim (the
 * incident's "1080p" torrent decoded 640x480), so once the picture renders, an automatic pick whose decoded class
 * sits below the chosen resolution floor is rejected and the player hops once, through its
 * existing automatic source switch, to the first other ranked release that meets the floor. With a 1080 floor that
 * rejects 720 and below. Fail open: a manual pick, no floor, live, trailers and unknown
 * dimensions always pass. Mirrors Apple `EpisodicAssetSanityPolicy.qualityVerdict`.
 */
internal object BingeQualityAdmission {
    /** The error overlay's reason once a rejected pick has no qualifying hop left. */
    const val BELOW_FLOOR_MESSAGE = "This stream plays below the previous episode's resolution. Pick another source to keep watching."

    fun rejects(width: Int, height: Int, floor: Int?, automatic: Boolean, isLive: Boolean, isTrailer: Boolean): Boolean {
        if (!automatic || floor == null || floor <= 0 || isLive || isTrailer || width <= 0 || height <= 0) return false
        val lines = decodedResolutionClass(width, height)
        // A few percent of crop (1916x796, 1276x534) still reaches its full rung.
        return lines.toLong() * 105 / 100 < (if (floor == 4000) 2160 else floor)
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

    /**
     * The hop target, by the binge rule: another row of the current add-on and release first, else the first other
     * ranked source whose label meets the floor. A playback that is not peer to peer never hops onto a raw P2P
     * torrent (the binge source-class rule). An unknown source cannot safely supply an automatic replacement; the
     * player then offers manual selection.
     */
    fun alternate(current: StreamSource?, options: List<StreamSource>, floor: Int, currentIsPeerToPeer: Boolean): StreamSource? {
        if (current == null) return null
        val preference = SeriesSourceSticky.Preference(current.addon, current.bingeGroup, floor)
        val qualifying = options.filter { option ->
            !playerSourceIsCurrent(option, current) &&
                StreamRanking.meetsQualityFloor(option, floor) &&
                StreamRanking.admitsBingeSource(option, preference, keepInstantSource = !currentIsPeerToPeer)
        }
        val watched = StreamRanking.signature(current)
        return qualifying.firstOrNull {
            StreamRanking.continuesWatchedRelease(it, it.addon, preference, current.bingeGroup, watched)
        } ?: qualifying.firstOrNull()
    }
}

/** The decoded-size check reads the engine's size for up to 3 s after the first frame, then fails open. */
private const val BINGE_QUALITY_SIZE_POLLS = 10
private const val BINGE_QUALITY_SIZE_POLL_MS = 300L

/**
 * Runs [BingeQualityAdmission] once per episode for an automatic pick that carries a floor. [hop] starts the
 * player's automatic source switch to a release meeting the floor and reports whether one began. Diagnostics
 * carry the decoded class and the floor only, never a release title, add-on or URL.
 */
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
        if ((floor == null && playable.watchPartyVideoId == null) || playable.isLive || playable.isTrailer ||
            exitRequested || !BingeQualityAdmission.rendersPicture(startupEvidence)) return@LaunchedEffect
        // Either engine may publish the decoded size a moment after the first frame; unknown stays admitted.
        var size: Pair<Int, Int>? = null
        for (attempt in 0 until BINGE_QUALITY_SIZE_POLLS) {
            size = BingeQualityAdmission.readDecodedSize(engine)
            if (size != null) break
            delay(BINGE_QUALITY_SIZE_POLL_MS)
        }
        val (width, height) = size ?: return@LaunchedEffect
        val decodedClass = BingeQualityAdmission.decodedResolutionClass(width, height)
        if (floor == null || !BingeQualityAdmission.rejects(width, height, floor, automatic = !playable.userForcedSource,
                isLive = playable.isLive, isTrailer = playable.isTrailer)) {
            accepted.value(playable, width, height)
            if (floor == null) return@LaunchedEffect
            DiagnosticsLog.log("binge", "decoded size admitted class=$decodedClass floor=$floor")
            return@LaunchedEffect
        }
        rejected.value()
        if (latch.value) return@LaunchedEffect
        latch.value = true
        val hopped = currentHop.value(floor)
        DiagnosticsLog.log("binge", "decoded size rejected class=$decodedClass floor=$floor hop=$hopped")
    }
}
