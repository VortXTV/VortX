package com.vortx.android.player

import android.os.SystemClock
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.skip.SkipTimeline
import com.vortx.android.sources.TrackViewer
import com.vortx.android.trickplay.CommunityPreviewBudget
import com.vortx.android.trickplay.PreviewSharing
import com.vortx.android.trickplay.permitsFrame
import com.vortx.android.trickplay.TrickplaySession
import com.vortx.android.VortXApplication
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull

internal class PlaybackPicture(
    val visit: PictureVisit,
    val settings: SeekPreviewSettings,
    val save: (SeekPreviewSettings) -> Boolean,
    val source: ScrubSource?,
)

/** Read-only images belong to the load. Only a new capture depends on the current seek revision. */
internal class ScrubSource(
    private val session: TrickplaySession, private val currentShield: () -> PreviewShield,
    private val settings: SeekPreviewSettings, private val current: () -> Long?,
) {
    val revision = session.previewRevision

    fun isCurrent() = current() != null
    val delayed get() = settings.delayMs > 0
    fun permits(from: Long, target: Long, captured: Long?): Boolean = current()?.let { played ->
        // The actual frame time owns the distance limit, even while the next decode is in flight.
        if (captured == null) from == target && currentShield().allows(target, target, played)
        else (!delayed || from == target) && permitsFrame(captured, target, currentShield(), played, settings.density)
    } == true

    suspend fun read(target: Long): TrickplaySession.PreviewBitmap? {
        val shield = currentShield()
        return settings.readAt(target, shield, current) { played ->
            session.loadPreviewAt(target, shield, played, settings.density)
        }
    }
}

@Composable
internal fun rememberPlaybackPicture(
    key: PlayerPlaybackSessionKey, engine: PlayerEngine, state: PlayerState, viewer: TrackViewer?,
    coordinator: PlayerSourceSwitchCoordinator, privateSession: Boolean, eligible: Boolean,
    timeline: SkipTimeline, scenes: List<SceneRange>?, waiting: Boolean,
    create: () -> TrickplaySession, canIssue: () -> Boolean,
): PlaybackPicture? {
    val playable = key.playable
    val renderer = engine as? PictureRenderer ?: return null
    // Keep the native load cap through temporary duration loss, opt-out and timeline changes.
    val starts = remember(engine, state.seekLoad) { CommunityPreviewBudget.Load() }
    if (privateSession || viewer == null || playable.isLive || playable.isTrailer ||
        playable.playbackContext?.owner?.profileId?.let { it != viewer.profileId } == true ||
        !state.startupEvidence.canPrepareQualityMenu || state.startupEvidence == PlaybackStartupEvidence.AUDIO_ONLY) return null
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsState()
    val load = state.seekLoad
    // Keep a mounted sheet through an unknown clock, but never start or serve one from it.
    val duration = if (state.durationMs <= 0 || isJunkPlayerDuration(state.durationMs, playable)) 0L else state.durationMs
    val revision = state.seekRevision
    val prefs = remember(viewer, context) { PreviewSharing(context, viewer) }
    var settings by remember(prefs) { mutableStateOf(prefs.previews()) }
    var reset by remember(prefs) { mutableIntStateOf(0) }
    DisposableEffect(prefs) {
        val listener = prefs.observePreviews { next ->
            if (next.density == PreviewDensity.OFF) reset++
            settings = next
        }
        onDispose { listener.close() }
    }
    val density = settings.density
    val retained = prefs.retained()
    val previews = retained && density != PreviewDensity.OFF
    var previous by remember { mutableStateOf(PreviewTimeline(key, engine, prefs, load, duration)) }
    val anchor = previous.follow(key, engine, prefs, load, duration)
    // Only a committed composition may advance the timeline.
    if (previous !== anchor) SideEffect { previous = anchor }
    if (anchor.durationMs <= 0L) return null
    val currentAnchor by rememberUpdatedState(anchor)
    fun currentClock() = currentAnchor === anchor &&
        engine.state.value.let { anchor.ownsClock(it.seekLoad, it.durationMs) }

    val mounted = remember(anchor, eligible) { coordinator.captureSourceWitness(key.outerSessionId) }
    val latestIssue by rememberUpdatedState(canIssue)
    val enabled by rememberUpdatedState(eligible)
    fun ownsLoad() = enabled && mounted?.invoke() == true && prefs.retained() && latestIssue() &&
        lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && currentClock()
    val ready = eligible && duration > 0L && phase.isAtLeast(Lifecycle.State.RESUMED) &&
        mounted?.invoke() == true && retained
    val budget = remember(key, engine, load) { PreviewBudget() }
    val breaker = remember(key, engine, load) { TrickplayCaptureCircuitBreaker() }
    // A deliberate scrub can look ahead. Catalogue spoiler masking still applies to episode cards.
    val shield = PreviewShield(anchor.durationMs, timeline, scenes, waiting, spoilerSafe = false)
    val liveShield by rememberUpdatedState(shield)
    // The cache key is stable. Reads and capture bounds still use the live millisecond clock.
    fun preciseShield() = shield.copy(duration = engine.state.value.durationMs)

    // Keep frames from this load across a pause. Scrubs and captures require a resumed, current visit.
    val session = if (!previews) null else
        remember(anchor, reset) {
            create().also {
                it.setDensity(density)
                it.attach(playable, anchor.durationMs)
            }
        }
    // A corrected timeline may need the previous server key again, within the shared cap.
    val downloads = remember(starts, session) { CommunityPreviewBudget(starts) }
    if (session != null) {
        DisposableEffect(session) {
            val initial = reset
            onDispose {
                if (initial != reset || settings.density == PreviewDensity.OFF || !prefs.retained()) session.stop()
                else session.finishAndFlush()
            }
        }
        DisposableEffect(session, ready, revision, shield) {
            onDispose { session.cancelReads() }
        }
        SideEffect { session.setDensity(density) }
    }

    if (!ready) return null
    val visit = remember(anchor, mounted) {
        PictureVisit(if (renderer.nativePictureColour) PictureOutput.COLOUR else PictureOutput.SHADE,
            current = { ownsLoad() && engine.canReplay(load) },
            write = { renderer.setPictureValues(load, it.first, it.second, it.third) })
    }
    DisposableEffect(visit) { onDispose { visit.close() } }

    fun clearVideo() = engine !is ExoPlayerEngine || engine.permitsStoredPreview(load)
    fun active() = ownsLoad() && liveShield == shield && engine.canReplay(load) && clearVideo()
    // While the renderer buffers a D-pad seek, its previously verified frames remain readable.
    val source = if (session == null || waiting || scenes == null || !clearVideo()) null else
        remember(visit, session, shield, settings) {
            val option = settings
            ScrubSource(session, ::preciseShield, option) {
                if (settings == option && active()) engine.currentPositionMs else null
            }
        }

    if (source != null && session != null && shield.permitsCommunity) {
        val network = (context as? VortXApplication)?.networkUse?.state?.collectAsState()?.value
        DisposableEffect(session, shield, network?.online) {
            val download = if (active()) session.beginCommunityPreview(shield, downloads) {
                mounted() && currentClock()
            } else null
            onDispose { download?.close() }
        }
    }
    if (source != null && session != null && !state.isPaused && state.hasPlaybackReceipt()) {
        LaunchedEffect(source, revision) {
            fun sample(): CaptureStamp? {
                val live = engine.state.value
                if (!active() || live.isPaused || live.seekRevision != revision || !live.hasPlaybackReceipt()) return null
                val position = engine.currentPositionMs
                // A coarse renderer tick may lag the actual frame. Guard the capture on both sides.
                val current = preciseShield()
                if (!current.allows(maxOf(0L, position - 1_000), position + 1_000, current.duration)) return null
                return CaptureStamp(load, revision, anchor.durationMs, position)
            }
            var firstSample = true
            while (!breaker.isDisabled() && !budget.exhausted) {
                if (!firstSample) delay(density.everyMs)
                firstSample = false
                val position = sample()?.position ?: continue
                if (session.hasSavedCapture(position, preciseShield(), density)) continue
                val before = sample() ?: continue
                if (!budget.begin(SystemClock.elapsedRealtime(), before.position, density)) continue
                var frame: ByteArray? = null
                val accepted: Boolean
                try {
                    frame = withTimeoutOrNull(budget.timeoutMs) { breaker.attempt { engine.captureFrameJpeg(480) } }
                } finally {
                    accepted = budget.finish(SystemClock.elapsedRealtime(), frame?.size ?: 0)
                }
                currentCoroutineContext().ensureActive()
                val after = sample() ?: continue
                if (!accepted || frame == null || !before.matches(after)) continue
                session.recordFrame(frame, before.position / 1000.0, videoHeightOf(engine))
            }
        }
    }
    return PlaybackPicture(visit, settings, save = { next ->
        if (ownsLoad() && prefs.setPreviews(next)) {
            settings = next
            if (next.density == PreviewDensity.OFF) session?.stop()
            true
        } else false
    }, source = source)
}
