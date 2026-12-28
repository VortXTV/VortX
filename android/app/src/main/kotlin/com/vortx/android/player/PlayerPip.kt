package com.vortx.android.player

import android.app.Activity
import android.app.AppOpsManager
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.os.Build
import android.util.Rational
import androidx.activity.ComponentActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.vortx.android.MainActivity
import com.vortx.android.R
import com.vortx.android.ui.tv.TvActivity

/** Explicit entry only. The browser does not require platform PiP. */
internal class PlayerPipHandle(
    val supported: Boolean,
    private val inPip: State<Boolean>,
    private val enterAction: () -> Unit,
    val canDock: () -> Boolean,
    private val pending: State<PictureLease?>? = null,
) {
    val isInPip: Boolean get() = inPip.value || pending?.value != null
    fun enter() = enterAction()
}

/// Pure aspect-ratio math for the PiP window, kept off android.util.Rational so it unit-tests on
/// the JVM. The framework REJECTS ratios outside [0.418410, 2.390000] (throws at
/// setPictureInPictureParams), so out-of-band video clamps to the nearest legal bound and unknown
/// video falls back to 16:9. Returns width to height.
internal fun pipAspect(width: Int, height: Int): Pair<Int, Int> {
    if (width <= 0 || height <= 0) return PIP_DEFAULT_ASPECT
    val ratio = width.toDouble() / height.toDouble()
    return when {
        ratio > PIP_MAX_RATIO -> PIP_WIDEST_ASPECT
        ratio < PIP_MIN_RATIO -> PIP_TALLEST_ASPECT
        else -> width to height
    }
}

/** Installed before the shell composes. A callback can arrive after the player has left, or
 * a new activity can be created in PiP without receiving a second mode transition. */
internal class PlayerPipHost {
    val request = mutableStateOf<PictureLease?>(null)

    fun install(activity: ComponentActivity): Boolean {
        if (activity.isInPictureInPictureMode) {
            activity.finish()
            return false
        }
        activity.addOnPictureInPictureModeChangedListener { info ->
            if (info.isInPictureInPictureMode && request.value?.active() != true) activity.finish()
        }
        return true
    }
}

// The phone and TV launchers are distinct activities in the same process. Store no activity,
// callback or media here. An older host must not reclaim the picture after a replacement mounts.
private var pictureOwner by mutableStateOf<Any?>(null)

@Composable
internal fun rememberPlayerPip(
    engine: PlayerEngine,
    session: PlayerPlaybackSessionKey,
    state: PlayerState,
    authority: PlayerAuthority?,
    sheet: PlayerSheetState,
    route: () -> Long,
    solo: () -> Boolean,
    local: () -> Boolean,
    current: () -> Boolean,
    onToggleUserPlayback: () -> Unit,
    onSeek: (Long) -> Unit,
    onClose: () -> Unit,
): PlayerPipHandle {
    val context = LocalContext.current
    val activity = remember(context) { context.findActivity() as? ComponentActivity }
    val mount = remember(activity, session, engine, state.seekLoad) { Any() }
    val liveCurrent by rememberUpdatedState(current)
    val liveSolo by rememberUpdatedState(solo)
    val liveLocal by rememberUpdatedState(local)
    val liveAuthority by rememberUpdatedState(authority)
    val toggle by rememberUpdatedState(onToggleUserPlayback)
    val seek by rememberUpdatedState(onSeek)
    val close by rememberUpdatedState(onClose)
    val inPip = remember(activity) { mutableStateOf(activity?.isInPictureInPictureMode == true) }
    val host = when (activity) {
        is MainActivity -> activity.pictureHost
        is TvActivity -> activity.pictureHost
        else -> null
    }
    if (activity == null || host == null) return PlayerPipHandle(false, inPip, {}, { false })
    var window by host.request
    // A successful framework call may still be cancelled by the window manager.
    LaunchedEffect(window, inPip.value) {
        val pending = window ?: return@LaunchedEffect
        if (inPip.value) return@LaunchedEffect
        kotlinx.coroutines.delay(2_000)
        if (window === pending && !activity.isInPictureInPictureMode) {
            pending.retire()
            window = null
            clearPip(activity)
        }
    }
    val video = session.playable
    fun eligible(): Boolean {
        if (activity.isFinishing || activity.isDestroyed || pictureOwner !== mount ||
            !activity.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) return false
        val sample = engine.state.value
        return canFloatVideo(
            adult = liveAuthority?.current?.invoke() == true,
            privateSession = video.privateSession != null, live = video.isLive, trailer = video.isTrailer,
            video = sample.seekLoad == state.seekLoad && sample.startupEvidence.canPrepareQualityMenu &&
                sample.startupEvidence != PlaybackStartupEvidence.AUDIO_ONLY,
            solo = liveSolo(), local = liveLocal(), current = liveCurrent(),
        )
    }
    val stage by activity.lifecycle.currentStateFlow.collectAsState()
    val supportedHost = remember(activity, stage) {
        runCatching {
            activity.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE) &&
                activityDeclaresPip(activity) && pipAllowed(activity)
        }.getOrDefault(false)
    }

    DisposableEffect(mount) {
        pictureOwner = mount
        onDispose { if (pictureOwner === mount) pictureOwner = null }
    }
    DisposableEffect(activity) {
        fun endWindow() {
            window?.retire()
            window = null
            clearPip(activity)
        }
        val listener = androidx.core.util.Consumer<androidx.core.app.PictureInPictureModeChangedInfo> { info ->
            inPip.value = info.isInPictureInPictureMode
            if (!inPip.value) endWindow()
            else if (window?.active() != true) activity.finish()
        }
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP && (inPip.value || activity.isInPictureInPictureMode)) {
                // Older releases have no custom close action. Do not leave background audio running.
                endWindow()
                if (!activity.isChangingConfigurations) activity.finish()
            }
        }
        activity.addOnPictureInPictureModeChangedListener(listener)
        activity.lifecycle.addObserver(observer)
        onDispose {
            activity.lifecycle.removeObserver(observer)
            activity.removeOnPictureInPictureModeChangedListener(listener)
            if (window != null) endWindow()
            // This is the shared shell. Never expose the next route in a revoked PiP window.
            if (activity.isInPictureInPictureMode && !activity.isChangingConfigurations) activity.finish()
        }
    }

    val lease = window
    val admitted = eligible()
    val allowed = lease != null && admitted && lease.active()
    LaunchedEffect(lease, allowed, inPip.value, state.isPaused) {
        if (lease == null) {
            if (window == null && activity.isInPictureInPictureMode) activity.finish()
            return@LaunchedEffect
        }
        if (window !== lease) return@LaunchedEffect
        if (!allowed || !lease.active()) {
            lease.retire()
            window = null
            clearPip(activity)
            if (activity.isInPictureInPictureMode || inPip.value) activity.finish()
        } else if (inPip.value) {
            runCatching { activity.setPictureInPictureParams(buildPipParams(activity, engine, lease)) }.getOrNull()
        }
    }

    // Register only for this system window. The action identity itself changes on every entry,
    // so an old PendingIntent cannot be updated into a command for a different player.
    DisposableEffect(lease, allowed, inPip.value) {
        if (lease == null || !allowed || !inPip.value) return@DisposableEffect onDispose {}
        val app = context.applicationContext
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(receiverContext: Context?, intent: Intent?) {
                val action = intent?.action ?: return
                if (window !== lease || !lease.accepts(action.substringAfterLast('.'), activity.isInPictureInPictureMode)) return
                when (action.substringBeforeLast('.')) {
                    PIP_ACTION_TOGGLE_PLAY -> toggle()
                    PIP_ACTION_SKIP_BACK -> seek(-SeekStepSetting.stepMs(app))
                    PIP_ACTION_SKIP_FORWARD -> seek(SeekStepSetting.stepMs(app))
                    PIP_ACTION_CLOSE -> {
                        lease.retire()
                        close()
                        activity.finish()
                    }
                }
            }
        }
        val filter = IntentFilter().apply {
            for (action in listOf(PIP_ACTION_TOGGLE_PLAY, PIP_ACTION_SKIP_BACK, PIP_ACTION_SKIP_FORWARD, PIP_ACTION_CLOSE))
                addAction("$action.${lease.id}")
        }
        ContextCompat.registerReceiver(app, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        onDispose { runCatching { app.unregisterReceiver(receiver) } }
    }

    fun canEnter() = eligible() && window == null &&
        activity.lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED) && !activity.isInPictureInPictureMode
    return PlayerPipHandle(
        supported = supportedHost && admitted && window == null,
        inPip = inPip,
        canDock = ::canEnter,
        pending = host.request,
        enterAction = enter@{
            if (!supportedHost || !canEnter() ||
                (sheet.value != ControlSheet.NONE && sheet.value != ControlSheet.MORE)) return@enter
            val source = PictureSource(engine, route(), engine.state.value.seekLoad)
            val request = PictureLease {
                source.matches(engine, route(), engine.state.value.seekLoad) && eligible() && sheet.value == ControlSheet.NONE
            }
            sheet.value = ControlSheet.NONE
            window = request
            val started = runCatching {
                pipAllowed(activity) && request.active() &&
                    activity.enterPictureInPictureMode(buildPipParams(activity, engine, request))
            }.getOrDefault(false)
            if (!started && window === request) {
                request.retire()
                window = null
                clearPip(activity)
                android.widget.Toast.makeText(context, R.string.mini_pip_unavailable, android.widget.Toast.LENGTH_SHORT).show()
            }
        },
    )
}

@Suppress("DEPRECATION")
private fun pipAllowed(activity: Activity): Boolean {
    val ops = activity.getSystemService(AppOpsManager::class.java) ?: return false
    val mode = ops.checkOpNoThrow(AppOpsManager.OPSTR_PICTURE_IN_PICTURE, activity.applicationInfo.uid, activity.packageName)
    return mode == AppOpsManager.MODE_ALLOWED || mode == AppOpsManager.MODE_DEFAULT
}

private fun clearPip(activity: Activity) {
    runCatching {
        val clear = PictureInPictureParams.Builder().setActions(emptyList())
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) clear.setAutoEnterEnabled(false)
        activity.setPictureInPictureParams(clear.build())
    }
}

/// Whether the hosting activity declares `android:supportsPictureInPicture` in the manifest.
/// Calling setPictureInPictureParams on one that does not THROWS, so this is checked, not assumed
/// (the check keeps this composable safe even if a future host forgets the manifest attribute).
/// ActivityInfo.FLAG_SUPPORTS_PICTURE_IN_PICTURE is @hide in the public SDK, so the manifest bit is
/// read by its frozen AOSP value; the surrounding runCatching keeps any platform surprise fail-soft.
private const val FLAG_SUPPORTS_PIP_MANIFEST = 0x400000

private fun activityDeclaresPip(activity: Activity): Boolean = runCatching {
    val info = activity.packageManager.getActivityInfo(activity.componentName, 0)
    (info.flags and FLAG_SUPPORTS_PIP_MANIFEST) != 0
}.getOrDefault(false)

private fun buildPipParams(context: Context, engine: PlayerEngine, lease: PictureLease): PictureInPictureParams {
    val (w, h) = pipAspect(videoWidthOf(engine), videoHeightForPip(engine))
    val paused = engine.state.value.isPaused
    fun action(name: String, icon: Int, description: Int): RemoteAction {
        val label = context.getString(description)
        val pending = PendingIntent.getBroadcast(
            context, 0, Intent("$name.${lease.id}").setPackage(context.packageName), PendingIntent.FLAG_IMMUTABLE,
        )
        return RemoteAction(Icon.createWithResource(context, icon), label, label, pending)
    }
    val builder = PictureInPictureParams.Builder().setAspectRatio(Rational(w, h))
        .setActions(listOf(
            action(PIP_ACTION_SKIP_BACK, android.R.drawable.ic_media_rew, R.string.mini_pip_skip_back),
            action(PIP_ACTION_TOGGLE_PLAY, if (paused) android.R.drawable.ic_media_play else android.R.drawable.ic_media_pause,
                if (paused) R.string.player_transport_play else R.string.player_transport_pause),
            action(PIP_ACTION_SKIP_FORWARD, android.R.drawable.ic_media_ff, R.string.mini_pip_skip_forward),
        ))
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        builder.setAutoEnterEnabled(false)
        builder.setSeamlessResizeEnabled(true)
    }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        builder.setCloseAction(action(PIP_ACTION_CLOSE, android.R.drawable.ic_menu_close_clear_cancel, R.string.mini_close))
    }
    return builder.build()
}

/// The source video WIDTH from the engine-agnostic playbackStats "Resolution" entry ("1920x1080"),
/// the same seam [PlayerScreen]'s videoHeightOf uses for trickplay. 0 when unknown.
private fun videoWidthOf(engine: PlayerEngine): Int {
    val resolution = runCatching { engine.playbackStats() }.getOrNull()
        ?.firstOrNull { it.first == "Resolution" }?.second ?: return 0
    return resolution.substringBefore('x', "").trim().toIntOrNull() ?: 0
}

/// The source video HEIGHT for the PiP aspect (same parse as trickplay's videoHeightOf, private to
/// PlayerScreen, re-derived here to keep the two files decoupled). 0 when unknown.
private fun videoHeightForPip(engine: PlayerEngine): Int {
    val resolution = runCatching { engine.playbackStats() }.getOrNull()
        ?.firstOrNull { it.first == "Resolution" }?.second ?: return 0
    return resolution.substringAfter('x', "").trim().toIntOrNull() ?: 0
}

private const val PIP_ACTION_TOGGLE_PLAY = "com.vortx.android.player.PIP_TOGGLE_PLAY"
private const val PIP_ACTION_SKIP_BACK = "com.vortx.android.player.PIP_SKIP_BACK"
private const val PIP_ACTION_SKIP_FORWARD = "com.vortx.android.player.PIP_SKIP_FORWARD"
private const val PIP_ACTION_CLOSE = "com.vortx.android.player.PIP_CLOSE"

/// The framework's legal PiP aspect band and the clamps/fallback used by [pipAspect].
private const val PIP_MAX_RATIO = 2.39
private const val PIP_MIN_RATIO = 0.42
private val PIP_DEFAULT_ASPECT = 16 to 9
private val PIP_WIDEST_ASPECT = 239 to 100
private val PIP_TALLEST_ASPECT = 42 to 100
