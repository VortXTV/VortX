package com.vortx.android.player

import android.content.Context
import android.content.SharedPreferences
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.MediaRouter
import android.os.Build
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.vortx.android.player.audio.AudioRoute
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfileStore
import kotlin.math.roundToInt

// Neither the connection id nor a route class identifies a saved speaker.
internal data class DelayOutput(val connection: Int, val key: String?) {
    fun confirmedBy(sinks: List<DelayOutput>) =
        if (key != null && sinks.singleOrNull { it.key == key } == this) this else copy(key = null)
}

private val bluetoothAddress = Regex("(?:[0-9A-F]{2}:){5}[0-9A-F]{2}")
private val maskedBluetoothAddress = Regex("XX:XX:XX:XX:[0-9A-F]{2}:[0-9A-F]{2}")

internal fun delayOutputKey(type: Int, address: String, product: String = ""): String? = when (type) {
    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER -> "speaker"
    AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, AudioDeviceInfo.TYPE_BLE_HEADSET, AudioDeviceInfo.TYPE_BLE_SPEAKER -> {
        val id = address.uppercase()
        when {
            id == "00:00:00:00:00:00" || id == "02:00:00:00:00:00" || id == "FF:FF:FF:FF:FF:FF" -> null
            bluetoothAddress.matches(id) -> captionScopeDigest("delay.bt.v1|$id")
            // Android may only report the final two bytes. Neither a model name nor a suffix alone
            // identifies a speaker. Keep the OS-provided combination local and require one sink.
            maskedBluetoothAddress.matches(id) && !id.endsWith(":00:00") && !id.endsWith(":FF:FF") &&
                product.isNotBlank() -> captionScopeDigest("delay.bt.mask.v1|$type|$id|${product.trim()}")
            else -> null
        }
    }
    else -> null
}

private fun AudioDeviceInfo.delayOutput() = DelayOutput(id, delayOutputKey(type, address, productName.toString()))

private fun delayOutput(context: Context): DelayOutput? {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return null
    return runCatching {
        val device = AudioRoute.reportedMediaSink(context) ?: return null
        val selected = device.delayOutput()
        if (selected.key == null) return selected
        val manager = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return null
        selected.confirmedBy(manager.getDevices(AudioManager.GET_DEVICES_OUTPUTS).mapNotNull {
            if (it.isSink) it.delayOutput() else null
        })
    }.getOrNull()
}

internal fun delayPrefix(viewer: String) = "delay.v1.$viewer."

internal data class OutputDelays(val personal: Int? = null, val shared: Int? = null) {
    val personalOrShared get() = (personal ?: shared)?.div(1000.0)
}

internal data class DelayReading(
    val output: DelayOutput? = null, val saved: OutputDelays = OutputDelays(), val seconds: Double = 0.0,
) {
    fun saveValue(shared: Boolean): Int? {
        if (seconds !in -60.0..60.0) return null
        val ms = (seconds * 10).roundToInt() * 100
        return if (shared) ms.takeUnless { it == 0 || it == saved.shared }
        else ms.takeUnless { it == saved.personal || it == (saved.shared ?: 0) }
    }
}

/** Held only by this viewer's open player. Never persisted or passed to another screen. */
internal class PlayerDelay {
    data class Adjustment(val origin: String?, val seconds: Double)
    @Volatile var temporary: Adjustment? = null
}

// Reopening a link to the same item keeps this episode's override. Never use a display title.
internal fun PlayerPlaybackSessionKey.delayItem(): Any {
    if (playable.isLive || playable.isTrailer || playable.privateSession != null) return this
    playable.playbackContext?.takeIf { it.contentId.isNotBlank() && it.videoId.isNotBlank() }?.let {
        return listOf(it.owner, it.type, it.contentId, it.videoId, it.season, it.episode)
    }
    return playable.mediaRef?.takeIf { it.hasUsableId && (!it.isSeries || it.season != null && it.episode != null) }
        ?.copy(title = null, year = null) ?: playable.watchPartyVideoId?.takeIf { it.isNotBlank() } ?: this
}

/** One item. Only an explicit press edits a device slot. */
internal class OutputDelaySession(
    private val file: SharedPreferences?, private val viewer: CaptionViewer?, private val live: Boolean,
    private val currentViewer: () -> CaptionViewer?, private val route: () -> DelayOutput?,
    private val player: PlayerDelay = PlayerDelay(),
    private val listener: () -> CaptionViewer? = currentViewer,
) {
    // Keep temporary adjustments per output for this episode only. A connection ID
    // can distinguish unnamed routes in memory, but must never enter preferences.
    private val manual = mutableMapOf<String?, Double>()
    private var currentOutput: String? = null
    private var station: Double? = null
    var reading by mutableStateOf(DelayReading())
        private set

    private fun saved(key: String?): OutputDelays {
        val preferences = file ?: return OutputDelays()
        if (key == null) return OutputDelays()
        fun read(scope: String) = runCatching { preferences.getInt(delayPrefix(scope) + key, Int.MIN_VALUE) }
            .getOrNull()?.takeIf { it in -60_000..60_000 && it % 100 == 0 }
        return OutputDelays(if (viewer != null) read(viewer.key) else null, read("shared"))
    }

    private fun delayFor(values: OutputDelays): Double =
        manual[currentOutput] ?: station ?: values.personalOrShared ?: player.temporary?.seconds ?: 0.0

    // Called outside the player's native lock, including for mpv's own same-engine reopen.
    fun beforeLoad(): Double {
        // Kids have no CaptionViewer. They hear only the device default. Private mounts have no file.
        // Playback can continue through a fresh selection receipt for the same account
        // and profile. Editing either slot still requires the original full receipt.
        val current = if (file != null && viewer != null) listener() else null
        if (file != null && viewer != null && (viewer.key != current?.key ||
                viewer.generation != current.generation || viewer.binding != current.binding)) {
            reading = DelayReading()
            return 0.0
        }
        val output = if (file != null) route() else null
        return synchronized(this) {
            if (!live && output != null) currentOutput = output.key ?: "connection.${output.connection}"
            // A transient route gap is not a switch. Keep hearing the last value, but
            // never offer a save until the current output can be confirmed again.
            val values = if (output == null) reading.saved else saved(output.key)
            val seconds = delayFor(values)
            reading = DelayReading(output, values, seconds)
            seconds
        }
    }

    fun refresh(engine: PlayerEngine) {
        val previous = reading.seconds
        val next = beforeLoad()
        if (previous != next) engine.setAudioDelay(next)
    }

    @Synchronized fun setStation(seconds: Double): Double {
        station = seconds
        reading = reading.copy(seconds = manual[currentOutput] ?: seconds)
        return reading.seconds
    }

    @Synchronized fun adjust(delta: Double): Double {
        val seconds = adjustedPlayerDelay(reading.seconds, delta)
        // Until an output is calibrated, keep ordinary adjustments for the whole episode.
        if (live || reading.saved.personalOrShared != null || currentOutput in manual) {
            manual[currentOutput] = seconds
        } else {
            player.temporary = PlayerDelay.Adjustment(currentOutput, seconds)
        }
        reading = reading.copy(seconds = seconds)
        return seconds
    }

    fun actions(admit: (() -> Boolean) -> Boolean, apply: (Double) -> Unit): SavedOutputDelay? {
        val shown = reading
        val key = shown.output?.key ?: return null
        if (live || viewer?.personal != true || file == null || viewer != currentViewer() || route() != shown.output) return null
        return SavedOutputDelay(shown) { shared, clear ->
            if (route() != shown.output) return@SavedOutputDelay false
            val changed = admit {
                if (viewer != currentViewer()) return@admit false
                synchronized(this) {
                    if (reading !== shown || saved(key) != shown.saved) return@synchronized false
                    val name = delayPrefix(if (shared) "shared" else viewer.key) + key
                    val value = if (shared) shown.saved.shared else shown.saved.personal
                    if (clear) {
                        if (value == null) return@synchronized false
                        file.edit().remove(name).apply()
                        manual.remove(currentOutput)
                    } else {
                        val next = shown.saveValue(shared) ?: return@synchronized false
                        file.edit().putInt(name, next).apply()
                        manual[currentOutput] = shown.seconds
                    }
                    if (player.temporary?.origin == currentOutput) player.temporary = null
                    val values = saved(key)
                    reading = shown.copy(saved = values, seconds = delayFor(values))
                    true
                }
            }
            if (changed && reading.seconds != shown.seconds) apply(reading.seconds)
            changed
        }
    }
}

internal class SavedOutputDelay(val shown: DelayReading, private val change: (Boolean, Boolean) -> Boolean) {
    private var retired = false
    fun retire() { retired = true }
    fun save(shared: Boolean) = !retired && change(shared, false)
    fun clear(shared: Boolean) = !retired && change(shared, true)
}

// A PIN protects the chooser. An adult who has unlocked this profile can set speaker
// timing without acquiring any of the separate caption, add-on or account permissions.
internal fun CaptionViewer.forOutputDelay(roster: AdmittedPickerRoster?, current: Any?): CaptionViewer {
    if (personal || roster == null || !roster.launchConfirmed || roster.needsSelection ||
        selection == null || selection !== current || mount !== roster.mount ||
        generation != roster.account.generation || key != CaptionViewer.key(roster.account.id, roster.activeID)) return this
    val profile = roster.profiles.singleOrNull { it.id == roster.activeID } ?: return this
    return if (profile.hasPin && !profile.isKids &&
        roster.sameViewer(mount, roster.account, roster.profiles, profile.id)) copy(personal = true) else this
}

internal fun newOutputDelaySession(
    context: Context, viewer: CaptionViewer?, live: Boolean, privateSound: Boolean, player: PlayerDelay,
): OutputDelaySession {
    val app = context.applicationContext
    fun permitted(viewer: CaptionViewer?): CaptionViewer? {
        if (viewer == null || viewer.personal) return viewer
        val store = ProfileStore.sharedOrNull() ?: return viewer
        return viewer.forOutputDelay(store.pickerRoster.value, store.preparedPlaybackAccess)
    }
    return OutputDelaySession(if (privateSound) null else captionFile(app), permitted(viewer), live,
        { permitted(CaptionViewer.current(app)) }, { delayOutput(app) }, player,
        { CaptionViewer.delayListener(app) })
}

@Composable
internal fun rememberSavedOutputDelay(
    session: OutputDelaySession, engine: PlayerEngine, route: Long, active: Boolean,
    admit: (() -> Boolean) -> Boolean,
): SavedOutputDelay? {
    if (!active || !engine.audioDelayAvailable) return null
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val latest by rememberUpdatedState(admit)
    val slot = remember(session, engine, route, lifecycle, session.reading) {
        session.actions({ action -> lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) && latest(action) },
            engine::setAudioDelay)
    } ?: return null
    DisposableEffect(slot) { onDispose { slot.retire() } }
    return slot
}

// The audio-device monitor covers connections. Selecting a different, already-connected Bluetooth
// output may instead be a media-route event. Re-check on first playback and when the sheet opens.
@Composable
internal fun ObserveOutputDelay(
    session: OutputDelaySession, engine: PlayerEngine, route: Long, started: Boolean, panel: Boolean,
    current: () -> Boolean,
) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return
    val app = LocalContext.current.applicationContext
    val active by rememberUpdatedState(current)
    LaunchedEffect(session, engine, route, started, panel) {
        if (active()) session.refresh(engine)
    }
    DisposableEffect(session, engine, app) {
        val router = runCatching { app.getSystemService(Context.MEDIA_ROUTER_SERVICE) as? MediaRouter }.getOrNull()
        val listener = object : MediaRouter.SimpleCallback() {
            override fun onRouteSelected(router: MediaRouter, type: Int, info: MediaRouter.RouteInfo) {
                if (active()) session.refresh(engine)
            }
            override fun onRouteChanged(router: MediaRouter, info: MediaRouter.RouteInfo) {
                if (active() && router.getSelectedRoute(MediaRouter.ROUTE_TYPE_LIVE_AUDIO) === info) session.refresh(engine)
            }
        }
        val registered = try {
            router?.addCallback(MediaRouter.ROUTE_TYPE_LIVE_AUDIO, listener)
            router
        } catch (_: RuntimeException) {
            null // The device monitor and opening the audio sheet still refresh the route.
        }
        onDispose {
            try { registered?.removeCallback(listener) } catch (_: RuntimeException) { /* Router already retired. */ }
        }
    }
}
