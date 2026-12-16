package com.vortx.android.player.tuning

import android.content.Context
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.os.SystemClock
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.model.Playable
import com.vortx.android.player.BufferTuningSetting
import com.vortx.android.player.DeviceMemoryTier
import com.vortx.android.player.DiskCacheSetting
import com.vortx.android.player.warm.NextVideoPlayback
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean

/** Keep an unstable sweep for the retry interval, but never use it to size a buffer or seed Media3. */
internal fun LinkSpeedProbe.Result.trustedBytesPerSecond(): Long? =
    sustainedBps.takeIf { stable && sampleCount >= 2 && it in 1..Long.MAX_VALUE / 8 }

internal class AdaptiveLinkSamples : SharedPreferences.OnSharedPreferenceChangeListener {
    private data class Sample(val network: Long, val atMs: Long, val result: LinkSpeedProbe.Result)
    private val latest = LinkedHashMap<String, Sample>()
    @Volatile var generation = Any()
        private set

    // Backup and sync restore these keys directly. Hold one listener for this process, not per player.
    private var watched: SharedPreferences? = null

    @Synchronized
    fun observe(settings: SharedPreferences) {
        if (settings === watched) return
        watched?.let {
            it.unregisterOnSharedPreferenceChangeListener(this)
            clear()
        }
        settings.registerOnSharedPreferenceChangeListener(this)
        watched = settings
    }

    @Synchronized
    override fun onSharedPreferenceChanged(settings: SharedPreferences, key: String?) {
        if (settings === watched && (key == null || key == AdaptiveProbeSetting.KEY || key == BufferTuningSetting.KEY)) {
            // Notifications can arrive after a second restore. Invalidate even when both keys are on again.
            clear()
        }
    }

    @Synchronized
    fun fresh(host: String, network: Long, nowMs: Long): LinkSpeedProbe.Result? {
        val sample = latest[host] ?: return null
        if (nowMs - sample.atMs !in 0 until 10L * 60 * 1000) {
            latest.remove(host)
            return null
        }
        return sample.result.takeIf { sample.network == network }
    }

    @Synchronized
    fun record(host: String, network: Long, nowMs: Long, result: LinkSpeedProbe.Result, started: Any) {
        if (started !== generation) return
        latest.remove(host)
        if (latest.size >= 32) latest.remove(latest.keys.first())
        latest[host] = Sample(network, nowMs, result)
    }

    @Synchronized
    fun clear() {
        generation = Any()
        latest.clear()
    }
}

/**
 * The facade that ties the adaptive-tuning pieces together and is read at the two engine construction
 * sites (ExoPlayer LoadControl, mpv demuxer config). It layers ON TOP of the merged RAM-tier ladder,
 * never replacing it: the RAM tier is the ceiling, [BufferIntentProfile] and the measured link speed
 * decide where inside it to sit.
 *
 * Responsibilities:
 *   - [currentPlan]: the [AdaptiveBufferPlan] for right now (RAM tier + intent + freshest link sweep).
 *   - [mpvRemoteReadAheadBytes]: mpv's per-file `demuxer-max-bytes` on the capable remote path, the
 *     RAM-tier value scaled by the plan fraction, then clamped by free disk and floored (the same floor +
 *     clamp the merged code used), so the merged behavior is the BALANCED-with-no-link case exactly.
 *   - [initialBitrateEstimate]: seed for ExoPlayer's bandwidth meter, from the measured link when known.
 *   - [noteStream]: record the just-loaded stream and, when opted in and on an unmetered link, kick a
 *     BACKGROUND link sweep against it so the NEXT play has a real measurement. Fail-soft and gated.
 *
 * All network work runs on [scope] (IO + SupervisorJob), never on a caller's thread, and a single
 * in-flight guard plus a per-host staleness window keep it from hammering a CDN.
 */
object AdaptiveTuning {

    private const val BYTES_PER_MB = 1024L * 1024

    /** mpv remote read-ahead floor: never below the merged conservative flat cap (128 MiB). */
    private const val MPV_REMOTE_FLOOR_BYTES = 128L * 1024 * 1024

    /** Apple-compatible absolute floor used only by the runtime shed ratio and paused clamp. */
    private const val MPV_RUNTIME_SHED_FLOOR_BYTES = 48L * 1024 * 1024

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val probing = AtomicBoolean(false)
    private val samples = AdaptiveLinkSamples()

    /** The full adaptive plan for the current device, intent, and freshest link sweep. */
    fun currentPlan(context: Context, linkBytesPerSecond: Long?): AdaptiveBufferPlan {
        val ramBudget = ramBudgetBytes(context)
        val intent = BufferIntentProfile.current(context)
        return AdaptiveBufferPlanner.plan(ramBudget, linkBytesPerSecond, intent)
    }

    /**
     * mpv's per-file forward read-ahead (bytes) on the capable remote path. The RAM-tier budget scaled by
     * the plan fraction, clamped to half of CURRENT free disk (as the merged code did), floored at
     * [MPV_REMOTE_FLOOR_BYTES]. With buffer tuning OFF, the plain floor (matching the merged flag-off path).
     */
    fun mpvRemoteReadAheadBytes(context: Context, plan: AdaptiveBufferPlan): Long {
        if (!BufferTuningSetting.isEnabled(context)) return MPV_REMOTE_FLOOR_BYTES
        val ramScaled = (ramBudgetBytes(context) * plan.ramFraction).toLong()
        val freeClamp = DiskCacheSetting.freeDiskBytes(context)
            ?.let { (it * DiskCacheSetting.FREE_DISK_FRACTION).toLong() }
        val clamped = if (freeClamp != null) minOf(ramScaled, freeClamp) else ramScaled
        return maxOf(clamped, MPV_REMOTE_FLOOR_BYTES)
    }

    /**
     * One DeviceMemoryTier rung below this device's normal read-ahead. WHY audit 05.4: Android previously
     * sized only at load time, so a runtime trim signal had no bounded shed target. The ratio preserves the
     * per-load intent/link/disk clamp while stepping down on the existing RAM-tier ladder.
     */
    fun oneStepDownReadAheadBytes(context: Context, normalBytes: Long): Long {
        val currentTierMb = DeviceMemoryTier.safeBufferMb(context)
        val lowerTierMb = when (currentTierMb) {
            200 -> 150
            250 -> 200
            500 -> 250
            1000 -> 500
            1600 -> 1000
            2000 -> 1600
            else -> currentTierMb
        }
        if (lowerTierMb >= currentTierMb) return normalBytes
        return (normalBytes * lowerTierMb / currentTierMb)
            .coerceAtLeast(MPV_RUNTIME_SHED_FLOOR_BYTES)
            .coerceAtMost(normalBytes)
    }

    /** The bandwidth meter needs bits per second. The default is only a cold-start estimate. */
    internal fun initialBitrateEstimate(linkBytesPerSecond: Long?): Long =
        linkBytesPerSecond?.times(8L) ?: DEFAULT_INITIAL_BITRATE_BPS

    /** Read once on load so the buffer and bandwidth meter use the same observed connection. */
    internal fun measuredLink(context: Context, playable: Playable): Long? {
        if (playable.communityJsTransport || playable.playbackLease is NextVideoPlayback ||
            playable.playbackLease is MediaServerPlayback) return null
        val network = probeNetwork(context) ?: return null
        val host = streamHost(playable.url) ?: return null
        return samples.fresh(host, network, SystemClock.elapsedRealtime())?.trustedBytesPerSecond()
    }

    internal fun streamHost(url: String?): String? {
        if (url == null || !(url.startsWith("http://", true) || url.startsWith("https://", true))) return null
        val host = LinkSpeedProbe.hostOf(url).lowercase()
        return host.takeUnless { it.isBlank() || it == "localhost" || it == "127.0.0.1" || it == "[::1]" || it == "::1" }
    }

    internal fun forgetMeasurements() = samples.clear()
    internal fun observeSettings(settings: SharedPreferences) = samples.observe(settings)

    /** A sweep can seed a later play only on its original, still permitted network and host. */
    fun noteStream(context: Context, url: String?, headers: Map<String, String>) {
        val target = url ?: return
        val started = samples.generation
        val network = probeNetwork(context) ?: return
        val host = streamHost(target) ?: return
        if (samples.fresh(host, network, SystemClock.elapsedRealtime()) != null) return
        if (!probing.compareAndSet(false, true)) return

        val appContext = context.applicationContext
        scope.launch {
            try {
                val result = LinkSpeedProbe.probe(target, headers) {
                    probeNetwork(appContext) == network && samples.generation === started
                } ?: return@launch
                samples.record(host, network, SystemClock.elapsedRealtime(), result, started)
            } finally {
                probing.set(false)
            }
        }
    }

    private fun ramBudgetBytes(context: Context): Long =
        DeviceMemoryTier.safeBufferMb(context).toLong() * BYTES_PER_MB

    /** A missing, changing or metered network invalidates the measurement. */
    private fun probeNetwork(context: Context): Long? = runCatching {
        if (!AdaptiveProbeSetting.isEnabled(context) || !BufferTuningSetting.isEnabled(context)) return null
        val manager = context.applicationContext.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return null
        val current = manager.activeNetwork ?: return null
        if (manager.isActiveNetworkMetered || manager.activeNetwork != current) return null
        current.networkHandle.takeUnless { it == 0L }
    }.getOrNull()

    private const val DEFAULT_INITIAL_BITRATE_BPS = 50_000_000L
}

/**
 * Opt-in kill switch for the background link-speed SWEEP. The RAM-tier + intent adaptive tuning is always
 * active (it costs nothing); this flag gates only the network measurement, which downloads a bounded
 * sample (~72 MiB) and so ships OFF by default and only ever runs on an UNMETERED connection. Stored in
 * the shared `vortx_settings` file.
 */
object AdaptiveProbeSetting {
    const val KEY = "vortx.player.adaptiveProbe"
    const val DEFAULT = false

    private const val SETTINGS_FILE = "vortx_settings"

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)

    fun isEnabled(context: Context): Boolean {
        val settings = prefs(context)
        AdaptiveTuning.observeSettings(settings)
        return settings.getBoolean(KEY, DEFAULT)
    }

    fun setEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY, enabled).apply()
        if (!enabled) AdaptiveTuning.forgetMeasurements()
    }
}
