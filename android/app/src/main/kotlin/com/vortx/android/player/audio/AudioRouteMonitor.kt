package com.vortx.android.player.audio

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner

/**
 * Audit 08.1: observes live output-route changes after the policy was applied at init or an explicit pick.
 * Without this bridge, Bluetooth, WiFi, or headphone changes during playback leave the old mode active, so
 * the bitstream-over-stereo silence guard can miss the newly active sink.
 */
class AudioRouteMonitor(
    context: Context,
    private val onRouteInvalidated: () -> Unit = {},
    private val onRouteChanged: () -> Unit,
) : DefaultLifecycleObserver {
    private val appContext = context.applicationContext
    private val audioManager = appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
    private val handler = Handler(Looper.getMainLooper())
    private val refreshGate = AudioRouteRefreshGate()
    private var callbackRegistered = false
    private var receiverRegistered = false

    private val notifyRouteChanged = Runnable {
        if (refreshGate.consume()) runCatching(onRouteChanged)
    }

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) = debounce()
        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) = debounce()
    }

    private val noisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY) debounce()
        }
    }

    override fun onStart(owner: LifecycleOwner) = start()

    override fun onStop(owner: LifecycleOwner) = stop()

    override fun onDestroy(owner: LifecycleOwner) = stop()

    /** Starts listening. Repeated calls are harmless and registration failures leave playback unchanged. */
    fun start() {
        if (!refreshGate.start()) return
        callbackRegistered = runCatching {
            audioManager?.registerAudioDeviceCallback(deviceCallback, handler)
            audioManager != null
        }.getOrDefault(false)
        receiverRegistered = runCatching {
            ContextCompat.registerReceiver(
                appContext,
                noisyReceiver,
                IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY),
                ContextCompat.RECEIVER_NOT_EXPORTED,
            )
            true
        }.getOrDefault(false)
        debounce(delayMs = 0L)
    }

    /** Stops listening and cancels any pending coalesced transaction. Repeated calls are harmless. */
    fun stop() {
        if (!refreshGate.stop()) return
        onRouteInvalidated()
        handler.removeCallbacks(notifyRouteChanged)
        if (callbackRegistered) runCatching { audioManager?.unregisterAudioDeviceCallback(deviceCallback) }
        if (receiverRegistered) runCatching { appContext.unregisterReceiver(noisyReceiver) }
        callbackRegistered = false
        receiverRegistered = false
    }

    private fun debounce(delayMs: Long = ROUTE_DEBOUNCE_MS) {
        if (!refreshGate.schedule()) return
        if (delayMs > 0L) onRouteInvalidated()
        // WHY: one physical route switch emits several device events; apply policy once after they settle.
        handler.removeCallbacks(notifyRouteChanged)
        handler.postDelayed(notifyRouteChanged, delayMs)
    }

    private companion object {
        const val ROUTE_DEBOUNCE_MS = 500L
    }
}

/** Pure idempotence/coalescing state behind [AudioRouteMonitor]'s main-thread Handler. */
internal class AudioRouteRefreshGate {
    private var started = false
    private var pending = false

    @Synchronized fun start(): Boolean {
        if (started) return false
        started = true
        pending = true
        return true
    }

    @Synchronized fun schedule(): Boolean {
        if (!started) return false
        pending = true
        return true
    }

    @Synchronized fun consume(): Boolean {
        if (!started || !pending) return false
        pending = false
        return true
    }

    @Synchronized fun stop(): Boolean {
        if (!started) return false
        started = false
        pending = false
        return true
    }
}
