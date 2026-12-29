package com.vortx.android.player

import android.app.Activity
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.Display
import android.view.WindowManager
import kotlin.math.abs

/**
 * The live source's frame rate (fps) plus its pixel size, read back from whichever [PlayerEngine] is
 * playing. This is the input the AFR ([AfrController]) needs: fps to pick a matching display mode, and
 * width/height so the picked mode keeps the current resolution (only the refresh rate should change).
 * Null until the engine has decoded enough to know its own rate.
 */
data class VideoFrameProfile(
    val fps: Double,
    val width: Int,
    val height: Int,
)

/** Shared with Apple. Read per play, and only applied when the display offers a matching mode. */
object MatchFrameRateSetting {
    const val KEY = "vortx.player.matchFrameRate"
    const val DEFAULT = true

    private const val SETTINGS_FILE = "vortx_settings"

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(SETTINGS_FILE, Context.MODE_PRIVATE)

    /** Whether AFR is armed. Read at player start, per play. Defaults to [DEFAULT]. */
    fun isEnabled(context: Context): Boolean = prefs(context).getBoolean(KEY, DEFAULT)

    /** Persist the viewer's choice. The write side of [isEnabled]. */
    fun setEnabled(context: Context, enabled: Boolean) {
        prefs(context).edit().putBoolean(KEY, enabled).apply()
    }
}

/** Some engines remount the current video when adding a subtitle or changing its output route. */
internal interface TvDisplayLoadOwner {
    fun displayMediaGeneration(): Long?
}

internal fun PlayerEngine.displayLoad(): Long? =
    if (this is TvDisplayLoadOwner) displayMediaGeneration() else state.value.seekLoad

/** A preferred mode is only a request. Hold the clock once this TV reports the requested mode. */
internal class TvDisplaySwitch(
    private val intent: PlaybackIntentController,
    private val engine: PlayerEngine,
    private val displayId: Int,
    private val targetModeId: Int,
) {
    private val load = engine.displayLoad()
    private var confirmed = false
    private var finished = false

    private fun validLoad() = engine.state.value.run {
        load != null && engine.displayLoad() == load && !hasError && !hasEnded && engineFallbackReason == null
    }

    fun observe(display: Int, mode: Int): Boolean {
        if (finished || display != displayId || mode != targetModeId) return false
        if (!confirmed && validLoad()) intent.beginDisplayChange(this, engine)
        confirmed = true
        return true
    }

    fun finish(resume: Boolean) {
        if (finished) return
        finished = true
        intent.endDisplayChange(this, resume && validLoad())
    }
}

/**
 * Android "Match Frame Rate" (AFR): detect the source video's frame rate and switch the Activity's
 * display mode to one that carries that rate, so a 24p film runs at a 24Hz-family mode instead of being
 * pulled to the panel's default 60Hz (the 3:2-pulldown judder in pans). Reverts on player exit. This is
 * the Android mirror of the Apple TV `HDRDisplayMode` Match-Frame-Rate path
 * (`app/Sources/Player/HDRDisplayMode.swift`), which on tvOS assigns an SDR `AVDisplayCriteria` carrying
 * the content rate; the Android analogue is a `Window.preferredDisplayModeId` chosen from
 * `Display.getSupportedModes()`, which renegotiates the HDMI link on an Android TV exactly the same way.
 *
 * WHY preferredDisplayModeId (and not `Surface.setFrameRate`): the render Surface is owned by the
 * engine's `SurfaceView`/`PlayerView` and is not reachable from here, whereas the window-level display
 * mode is a property of the hosting Activity and IS the documented Android-TV AFR lever. Setting a
 * preferred mode whose resolution equals the current mode's and whose refresh rate matches the content
 * makes the platform switch only the refresh rate, so the panel drops its pulldown. `Surface.setFrameRate`
 * (API 30+) is the per-surface hint and would live inside the engine; this window-level switch is the
 * stronger, cross-engine equivalent and needs no engine plumbing.
 *
 * FAIL-SOFT everywhere: a phone (or any panel) that exposes no alternate mode at the content rate simply
 * keeps its current mode, so this is a no-op on hardware that cannot honor it and never blocks playback.
 * All window writes hop to the main thread; frame-rate readback polls the live engine until the rate is
 * known (the demuxer reports it a beat after the first frames), then applies once.
 */
class AfrController internal constructor(
    private val activity: Activity,
    private val tvIntent: PlaybackIntentController?,
    private val currentLoad: () -> Boolean,
) {
    constructor(activity: Activity) : this(activity, null, { true })

    private val handler = Handler(Looper.getMainLooper())

    /** The mode id the window carried before AFR touched it, restored on [stop]. 0 == platform default. */
    private var originalPreferredModeId: Int = 0
    private var captured = false
    private var applied = false
    private var stopped = false
    private var pollAttempts = 0
    private var tvSwitch: TvDisplaySwitch? = null

    /**
     * Begin matching: poll [engine] for its [VideoFrameProfile] and, once the rate is known, switch the
     * window to a matching display mode. Idempotent per instance; call [stop] to revert. Safe to call with
     * an engine that never reports a rate (it just polls out and does nothing).
     */
    // SETTLE GATE (audit 05.6): a display-mode switch is not instant. The panel takes up to a couple of
    // seconds to relock at the new rate, and during that transition the compositor delivers no new frames
    // and the clock can appear frozen. Anything sampling playback health in that window (the stall/start
    // watchdog, trickplay capture) would misread hardware transition as a dead source or bank an
    // unrendered frame. Apple gets this for free: AVDisplayManager coordinates the switch with playback.
    // Also hold TV playback during a confirmed rate change so the panel can relock without losing dialogue.
    @Volatile
    private var settlingUntilElapsedMs = 0L

    /** True from a mode switch until [SETTLE_WINDOW_MS] elapses; see the settle-gate note above. */
    fun isSettling(): Boolean = SystemClock.elapsedRealtime() < settlingUntilElapsedMs

    fun start(engine: PlayerEngine) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            handler.post { start(engine) }
            return
        }
        if (stopped) return
        pollAttempts = 0
        pollForRate(engine)
    }

    private fun pollForRate(engine: PlayerEngine) {
        if (stopped || applied || !currentLoad()) return
        val profile = runCatching { engine.videoFrameProfile() }.getOrNull()
        if (profile != null && profile.fps > 0.0) {
            applyMatch(profile, engine)
            return
        }
        pollAttempts += 1
        if (pollAttempts >= MAX_POLL_ATTEMPTS) return
        handler.postDelayed({ pollForRate(engine) }, POLL_INTERVAL_MS)
    }

    private fun applyMatch(profile: VideoFrameProfile, engine: PlayerEngine) {
        if (stopped || applied) return
        val display = displayOf(activity) ?: return
        val current = display.mode ?: return
        val target = bestModeFor(display.supportedModes.toList(), current, profile.fps) ?: run {
            Log.i(TAG, "AFR: no display mode matches ${"%.3f".format(profile.fps)}fps; leaving panel as-is")
            return
        }
        if (target.modeId == current.modeId) return
        if (!captured) {
            originalPreferredModeId = activity.window.attributes.preferredDisplayModeId
            captured = true
        }
        if (!setPreferredModeId(target.modeId)) return
        applied = true
        settlingUntilElapsedMs = SystemClock.elapsedRealtime() + SETTLE_WINDOW_MS
        if (tvIntent != null && current.refreshRate != target.refreshRate) {
            val change = TvDisplaySwitch(tvIntent, engine, display.displayId, target.modeId)
            tvSwitch = change
            observeSwitch(change)
        }
        Log.i(
            TAG,
            "AFR: requested mode ${target.modeId} " +
                "(${target.physicalWidth}x${target.physicalHeight}@${"%.3f".format(target.refreshRate)}) " +
                "for source ${"%.3f".format(profile.fps)}fps",
        )
    }

    private fun observeSwitch(change: TvDisplaySwitch) {
        if (stopped || !currentLoad() || !isSettling()) return
        // HDMI negotiation can briefly detach the display. Keep observing until the deadline.
        val display = displayOf(activity)
        val modeId = runCatching { display?.mode?.modeId }.getOrNull()
        if (display != null && modeId != null && change.observe(display.displayId, modeId)) {
            settlingUntilElapsedMs = SystemClock.elapsedRealtime() + SETTLE_WINDOW_MS
            handler.postDelayed({ change.finish(resume = !stopped && currentLoad()) }, SETTLE_WINDOW_MS)
        } else {
            handler.postDelayed({ observeSwitch(change) }, MODE_CHECK_MS)
        }
    }

    /** Revert to the display mode the window had before AFR touched it. Safe to call repeatedly. */
    fun stop() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            handler.post { stop() }
            return
        }
        stopped = true
        handler.removeCallbacksAndMessages(null)
        tvSwitch?.finish(resume = false)
        tvSwitch = null
        settlingUntilElapsedMs = 0L
        if (captured && applied) {
            setPreferredModeId(originalPreferredModeId)
            Log.i(TAG, "AFR: reverted to mode $originalPreferredModeId")
        }
        applied = false
    }

    private fun setPreferredModeId(modeId: Int): Boolean = runCatching {
        val params = activity.window.attributes
        params.preferredDisplayModeId = modeId
        activity.window.attributes = params
        true
    }.onFailure { Log.w(TAG, "AFR: could not set preferredDisplayModeId=$modeId (${it.message})") }
        .getOrDefault(false)

    companion object {
        private const val TAG = "VortxAfr"

        /** Poll cadence + ceiling while waiting for the demuxer to report the container rate (~5s total). */
        private const val POLL_INTERVAL_MS = 250L
        private const val MODE_CHECK_MS = 50L

        /** Upper bound on confirmation, then a separate bounded hold for the panel to relock. */
        private const val SETTLE_WINDOW_MS = 2_500L
        private const val MAX_POLL_ATTEMPTS = 20

        /** How close a mode's refresh rate must be to an integer multiple of the content rate to count. */
        private const val RATE_TOLERANCE_HZ = 0.30

        /** The largest multiple of the content rate a panel mode may run at and still be a clean match. */
        private const val MAX_RATE_MULTIPLE = 4

        /**
         * The display that hosts [activity]. `Activity.getDisplay()` is API 30+; below that the window
         * manager's default display is the correct (single) display for the Activity. Never throws.
         */
        private fun displayOf(activity: Activity): Display? = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                activity.display
            } else {
                @Suppress("DEPRECATION")
                (activity.getSystemService(Context.WINDOW_SERVICE) as? WindowManager)?.defaultDisplay
            }
        }.getOrNull()

        /**
         * Pick the display mode that best matches [fps] while keeping the CURRENT resolution: only a mode
         * whose pixel size equals [current]'s is eligible (AFR changes the refresh rate, never the
         * resolution). A mode qualifies when its refresh rate is within [RATE_TOLERANCE_HZ] of an integer
         * multiple (1..[MAX_RATE_MULTIPLE]) of the content rate, so 23.976p matches a 24/48/72Hz mode,
         * 25p a 50Hz mode, 30p a 60Hz mode. Among qualifiers the closest exact match wins, then the lowest
         * multiple (a native 24Hz beats 48Hz for a 24p film). Returns null when nothing qualifies, which
         * keeps the panel on its current mode. Pure over the mode list, so it is unit-testable.
         */
        internal fun bestModeFor(
            modes: List<Display.Mode>,
            current: Display.Mode,
            fps: Double,
        ): Display.Mode? {
            if (fps <= 0.0) return null
            data class Scored(val mode: Display.Mode, val error: Double, val multiple: Int)
            return modes
                .asSequence()
                .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight }
                .mapNotNull { mode ->
                    var best: Scored? = null
                    for (k in 1..MAX_RATE_MULTIPLE) {
                        val error = abs(mode.refreshRate - fps * k)
                        if (error <= RATE_TOLERANCE_HZ && (best == null || error < best.error)) {
                            best = Scored(mode, error, k)
                        }
                    }
                    best
                }
                .minWithOrNull(compareBy({ it.error }, { it.multiple }))
                ?.mode
        }
    }
}
