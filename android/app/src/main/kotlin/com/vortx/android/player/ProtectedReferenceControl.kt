package com.vortx.android.player

import android.hardware.display.DisplayManager
import android.media.MediaCodecList
import android.media.MediaDrm
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.Display
import android.view.SurfaceView
import android.view.View
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.drm.KeyRequestInfo
import com.vortx.android.VortXApplication
import com.vortx.android.config.RemoteConfig
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private val generation = AtomicLong()
private fun enabled() = RemoteConfig.isFeatureOn("protectedDashReference", false)

/** A settings-only test. No Playable, launch intent, media session, player router or history. */
@Composable
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
internal fun ProtectedReferenceControl() {
    if (!enabled()) return
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val view = LocalView.current
    val store = ProfileStore.sharedOrNull() ?: return
    val roster = store.pickerRoster.collectAsStateWithLifecycle().value
    val access = store.preparedPlaybackAccess
    val epoch = PlaybackOwnerEpoch.capture()
    var run by remember(roster, access) { mutableStateOf<ReferenceRun?>(null) }
    var unavailable by remember(roster, access) { mutableStateOf(false) }
    Text("Play Axinom’s public DASH ClearKey test for up to two minutes. This contacts Axinom for the sample and a temporary licence. Requires one secure Android display. It does not certify an internal panel or HDCP.")
    TextButton(onClick = {
        if (run == null) {
            run = runCatching { ReferenceRun.capture(app, view.display, roster, epoch, access) }.getOrNull()
            unavailable = run == null
        }
    }) { Text("Play protected test video") }
    if (unavailable) Text("Choose an adult profile on a supported device with one secure display.")
    val current = run ?: return
    fun dismiss() { current.stop(); run = null }
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { dismiss() }
    DisposableEffect(current) {
        current.observe()
        onDispose { current.stop() }
    }
    Dialog(onDismissRequest = ::dismiss, properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn)) {
        val lifecycle = LocalLifecycleOwner.current.lifecycle
        val context = LocalContext.current
        val surface = remember(current) { SurfaceView(context).apply { setSecure(true) } }
        Surface {
            Column(Modifier.padding(16.dp)) {
                if (!current.stopped) {
                    AndroidView(factory = { surface }, modifier = Modifier.fillMaxWidth().aspectRatio(16f / 9f))
                }
                Text(current.message)
                TextButton(onClick = ::dismiss) { Text("Close test") }
            }
        }
        LaunchedEffect(current) {
            while (!surface.holder.surface.isValid && !current.stopped) {
                withFrameNanos { }
                current.checkTime()
            }
            if (current.stopped) return@LaunchedEffect
            if (!lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) current.stop()
            else current.start(surface)
            while (!current.stopped) {
                withFrameNanos { }
                if (!surface.holder.surface.isValid || !lifecycle.currentState.isAtLeast(Lifecycle.State.RESUMED)) current.stop()
                else current.checkTime()
            }
        }
    }
}

private fun secureDisplay(manager: DisplayManager, display: Display?): Boolean = runCatching {
    val flags = Display.FLAG_SECURE or Display.FLAG_SUPPORTS_PROTECTED_BUFFERS
    display != null && display.displayId == Display.DEFAULT_DISPLAY && display.isValid &&
        display.state == Display.STATE_ON && (display.flags and flags) == flags &&
        (display.flags and Display.FLAG_PRESENTATION) == 0 &&
        manager.displays.singleOrNull()?.displayId == display.displayId
}.getOrDefault(false)

@UnstableApi
internal class ReferenceRun private constructor(
    private val app: VortXApplication,
    private val displays: DisplayManager,
    private val display: Display,
    private val session: VortxNativeSession,
    private val profile: String,
    private val tapped: Long,
    private val viewerCurrent: () -> Boolean,
) : DisplayManager.DisplayListener {
    companion object {
        fun capture(app: VortXApplication, display: Display?, roster: AdmittedPickerRoster?,
                    owner: PlaybackOwnerToken?, access: Any?): ReferenceRun? {
            val tapped = SystemClock.elapsedRealtime()
            // Exclude pre-27 ClearKey compatibility transforms. Only opaque platform replies here.
            if (Build.VERSION.SDK_INT < 27 || display == null || access == null || roster == null ||
                owner == null || !PlaybackOwnerEpoch.isCurrent(owner) || !enabled()) return null
            val displays = app.getSystemService(DisplayManager::class.java) ?: return null
            if (!secureDisplay(displays, display)) return null
            val manager = app.syncManager ?: return null
            val store = ProfileStore.sharedOrNull() ?: return null
            if (!app.isPickerRosterCurrent(manager, roster)) return null
            val session = roster.mount as? VortxNativeSession ?: return null
            val revision = session.updates.value
            val availability = session.playlistUpdates.value
            val profile = roster.profiles.singleOrNull { it.id == roster.activeID } ?: return null
            if (profile.isKids || profile !== store.active ||
                roster.comparisonAccess(store.profiles, profile, store.needsPicker, profile.id) == null) return null
            fun current() = PlaybackOwnerEpoch.isCurrent(owner) && store.preparedPlaybackAccess === access &&
                session.updates.value == revision && session.playlistUpdates.value == availability &&
                app.isPickerRosterCurrent(manager, roster) && enabled()
            if (!current()) return null
            return ReferenceRun(app, displays, display, session, profile.id, tapped, ::current)
        }
    }

    private fun elapsed() = SystemClock.elapsedRealtime() - tapped
    private val trial = ReferenceTrial(generation.incrementAndGet(), ::elapsed, viewerCurrent)
    @Volatile private var admittedOwner: VortxNativeOwner? = null
    fun live() = trial.live()
    fun beginLicence() = canRequest() && trial.beginLicence()
    fun canRequest() = trial.live() && secureDisplay(displays, display) &&
        admittedOwner?.let(session::retainsPlaybackOwner) == true && trial.live()
    private var transport: ReferenceMedia3? = null
    private var player: ExoPlayer? = null
    private var displayed: SurfaceView? = null
    var stopped by mutableStateOf(false)
        private set
    var message by mutableStateOf("Checking this device and profile…")
        private set

    fun observe() {
        runCatching { displays.registerDisplayListener(this, Handler(Looper.getMainLooper())) }
            .onFailure { stop() }
    }
    override fun onDisplayAdded(displayId: Int) = stop()
    override fun onDisplayRemoved(displayId: Int) = stop()
    override fun onDisplayChanged(displayId: Int) = stop()

    fun checkTime() {
        if (stopped) return
        if (!viewerCurrent() || !display.isValid) stop()
        else if ((player == null && elapsed() >= 30_000) || (player != null && !trial.live())) {
            stop("The test expired. Start it again.")
        }
    }

    suspend fun start(surface: SurfaceView) {
        if (stopped || surface.display?.displayId != display.displayId || !viewerCurrent()) return stop()
        val supported = withContext(Dispatchers.Default) {
            runCatching {
                val codecs = MediaCodecList(MediaCodecList.REGULAR_CODECS)
                val device = ReferenceDevice(
                    secureDisplay(displays, display),
                    MediaDrm.isCryptoSchemeSupported(C.CLEARKEY_UUID, "video/mp4"),
                    codecs.findDecoderForFormat(MediaFormat.createVideoFormat("video/avc", 1920, 1080)) != null &&
                        codecs.findDecoderForFormat(MediaFormat.createAudioFormat("audio/mp4a-latm", 48000, 2)) != null,
                )
                val owner = session.withCurrentRead { it.owner }
                val accepted = owner.profileID == profile && trial.authorise(profile, device) { session.resolve(it, owner) }
                if (accepted && session.retainsPlaybackOwner(owner)) admittedOwner = owner
                accepted && canRequest()
            }.getOrDefault(false)
        }
        if (!supported || !ready(surface)) return stop("This profile, engine or display cannot start the test.")
        runCatching {
            val media = ReferenceMedia3(this).also { transport = it }
            val local = ExoPlayer.Builder(app).setUsePlatformDiagnostics(false).build().also { player = it }
            local.setAudioAttributes(AudioAttributes.DEFAULT, true)
            local.addAnalyticsListener(object : AnalyticsListener {
                override fun onDrmKeysLoaded(eventTime: AnalyticsListener.EventTime, keyRequestInfo: KeyRequestInfo) {
                    if (stopped || player !== local || !trial.keysLoaded() || !ready(surface) || !trial.presentable()) {
                        stop()
                        return
                    }
                    message = "Licence accepted. Starting the test…"
                    displayed = surface
                    local.setVideoSurfaceView(surface)
                    if (trial.presentable()) local.play() else stop()
                }
                override fun onDrmKeysRemoved(eventTime: AnalyticsListener.EventTime) = stop()
                override fun onDrmSessionManagerError(eventTime: AnalyticsListener.EventTime, error: Exception) =
                    stop("The test licence was unavailable.")
            })
            local.addListener(object : Player.Listener {
                override fun onIsPlayingChanged(isPlaying: Boolean) {
                    if (isPlaying && !stopped) {
                        if (!trial.presentable()) stop() else message = "Playing Axinom’s protected test video"
                    }
                }
                override fun onPlayerError(error: PlaybackException) = stop("The test video could not be played.")
                override fun onPlaybackStateChanged(playbackState: Int) {
                    if (playbackState == Player.STATE_ENDED) stop("Test finished.")
                }
            })
            local.setMediaSource(media.source())
            if (!ready(surface)) return stop()
            message = "Waiting for the test licence…"
            local.prepare()
        }.onFailure { stop("Protected playback is unavailable on this device.") }
    }

    private fun ready(surface: SurfaceView) = !stopped && surface.holder.surface.isValid &&
        surface.display?.displayId == display.displayId && secureDisplay(displays, display) && trial.live()

    fun stop(reason: String = "The test stopped. Check your profile and display.") {
        if (stopped) return
        stopped = true
        trial.close()
        displayed?.visibility = View.INVISIBLE
        displayed = null
        transport?.close()
        transport = null
        displays.unregisterDisplayListener(this)
        val local = player
        player = null
        local?.release()
        message = reason
    }
}
