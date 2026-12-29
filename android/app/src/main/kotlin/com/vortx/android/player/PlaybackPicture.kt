package com.vortx.android.player

import android.graphics.Bitmap
import android.os.SystemClock
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.skip.SkipTimeline
import com.vortx.android.sources.TrackViewer
import com.vortx.android.trickplay.CommunityPreviewBudget
import com.vortx.android.trickplay.PreviewSharing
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

/** One immutable request owner per seek revision, visit, protection plan and preview setting. */
internal class ScrubSource(
    private val session: TrickplaySession, private val shield: PreviewShield,
    private val settings: SeekPreviewSettings, private val current: () -> Long?,
) {
    val revision = session.previewRevision

    fun isCurrent() = current() != null
    fun permits(target: Long): Boolean = current()?.let { shield.allows(target, target, it) } == true

    suspend fun read(target: Long): Bitmap? = settings.readAt(target, shield, current) { played ->
        session.loadPreviewAt(target, shield, played, settings.density)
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
    val downloads = remember(key, engine, state.seekLoad) { CommunityPreviewBudget() }
    if (privateSession || viewer == null || playable.isLive || playable.isTrailer ||
        playable.playbackContext?.owner?.profileId?.let { it != viewer.profileId } == true ||
        !state.startupEvidence.canPrepareQualityMenu || state.startupEvidence == PlaybackStartupEvidence.AUDIO_ONLY ||
        state.durationMs <= 0 || isJunkPlayerDuration(state.durationMs, playable)) return null
    val context = LocalContext.current.applicationContext
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val phase by lifecycle.currentStateFlow.collectAsState()
    val load = state.seekLoad
    val duration = state.durationMs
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
    val mounted = remember(key, engine, load, eligible) { coordinator.captureSourceWitness(key.outerSessionId) }
    val latestIssue by rememberUpdatedState(canIssue)
    val enabled by rememberUpdatedState(eligible)
    fun ownsLoad() = enabled && mounted?.invoke() == true && prefs.retained() && latestIssue() &&
        lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) &&
        engine.state.value.let { it.seekLoad == load && it.durationMs == duration }
    val ready = eligible && phase.isAtLeast(Lifecycle.State.RESUMED) && mounted?.invoke() == true && prefs.retained()
    val budget = remember(key, engine, load) { PreviewBudget() }
    val breaker = remember(key, engine, load) { TrickplayCaptureCircuitBreaker() }
    // A deliberate scrub can look ahead. Catalogue spoiler masking still applies to episode cards.
    val shield = PreviewShield(duration, timeline, scenes, waiting, spoilerSafe = false)
    val liveShield by rememberUpdatedState(shield)
    val density = settings.density

    // Keep frames from this load across a pause. Scrubs and captures require a resumed, current visit.
    val session = if (density == PreviewDensity.OFF || !prefs.retained()) null else
        remember(key, engine, load, duration, prefs, reset) {
            create().also {
                it.setDensity(density)
                it.attach(playable, duration)
            }
        }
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
    val visit = remember(key, engine, load, duration, prefs, mounted) {
        PictureVisit(if (renderer.nativePictureColour) PictureOutput.COLOUR else PictureOutput.SHADE,
            current = { ownsLoad() && engine.canReplay(load) },
            write = { renderer.setPictureValues(load, it.first, it.second, it.third) })
    }
    DisposableEffect(visit) { onDispose { visit.close() } }

    fun clearVideo() = engine !is ExoPlayerEngine || engine.permitsStoredPreview(load)
    fun active() = ownsLoad() && engine.state.value.let { it.seekRevision == revision && it.hasPlaybackReceipt() } &&
        liveShield == shield && engine.canReplay(load) && clearVideo()
    val source = if (session == null || !state.hasPlaybackReceipt() || waiting || scenes == null || !clearVideo()) null else
        remember(visit, session, shield, settings, revision) {
            val option = settings
            ScrubSource(session, shield, option) {
                if (settings == option && active()) engine.currentPositionMs else null
            }
        }

    if (source != null && session != null && shield.permitsCommunity) {
        val network = (context as? VortXApplication)?.networkUse?.state?.collectAsState()?.value
        DisposableEffect(session, shield, network?.online) {
            val download = if (active()) session.beginCommunityPreview(shield, downloads) {
                mounted() && engine.state.value.let {
                    it.seekLoad == load && it.durationMs == duration
                }
            } else null
            onDispose { download?.close() }
        }
    }
    if (source != null && session != null && !state.isPaused) {
        LaunchedEffect(source) {
            fun sample(): CaptureStamp? {
                if (!active() || engine.state.value.isPaused) return null
                val position = engine.currentPositionMs
                // A coarse renderer tick may lag the actual frame. Guard the capture on both sides.
                if (!shield.allows(maxOf(0L, position - 1_000), position + 1_000, duration)) return null
                return CaptureStamp(load, revision, duration, position)
            }
            while (!breaker.isDisabled() && !budget.exhausted) {
                delay(density.everyMs)
                val position = sample()?.position ?: continue
                if (session.hasSavedCapture(position, shield, density)) continue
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
