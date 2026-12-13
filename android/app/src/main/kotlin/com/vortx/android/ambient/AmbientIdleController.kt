package com.vortx.android.ambient

import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/**
 * Ambient screen: after the TV shell has sat untouched for the chosen delay, Android TV shows the viewer's own
 * shows full screen, drifting slowly and dimming in steps, and after the maximum time hands the screen back to
 * the system screen saver or sleep. Off until the viewer turns it on.
 *
 * These are the pure rules only, the Android twin of Apple's AmbientIdleController.swift. Both replay
 * scripts/fixtures/ambient-idle-v1.json.
 */
object AmbientIdleController {
    // Settings (all three stay on the device, see SettingsBackup.DEVICE_LOCAL_KEYS).
    const val ENABLED_KEY = "vortx.ambient.enabled"
    const val ENABLED_DEFAULT = false
    const val DELAY_KEY = "vortx.ambient.delayMinutes"
    const val DELAY_DEFAULT_MINUTES = 5
    val DELAY_CHOICES: List<Int> = listOf(2, 5, 10, 15, 30)
    const val GENERIC_ART_KEY = "vortx.ambient.genericArt"
    const val GENERIC_ART_DEFAULT = false

    /** Remote config `features.ambientScreen`: false stops ambient everywhere without an update. */
    const val REMOTE_FEATURE = "ambientScreen"
    const val REMOTE_DEFAULT = true

    /** After this long on screen the system takes over again (screen saver or sleep). */
    const val MAXIMUM_MINUTES = 60
    const val SLIDE_SECONDS = 20

    /** One brightness step every quarter of an hour: full, then three gentler steps down. */
    private const val DIM_STEP_SECONDS = 900.0
    private val DIM_LEVELS = listOf(1.0, 0.75, 0.55, 0.4)

    /** The slow drift that keeps a still picture off the same pixels: dp either side of centre, and periods. */
    private const val DRIFT_X = 40.0
    private const val DRIFT_Y = 24.0
    private const val DRIFT_PERIOD_X = 600.0
    private const val DRIFT_PERIOD_Y = 420.0

    /** A stored switch reads as on only when it really is a switch that is on. */
    fun isEnabled(stored: Any?): Boolean = stored == true

    fun usesGenericArt(stored: Any?): Boolean = stored == true

    /** Reads a stored delay of any number type; anything else reads as the default. */
    fun readDelayMinutes(stored: Any?): Int = delayMinutes((stored as? Number)?.toInt())

    /** A stored delay that is not one of the offered choices reads as the default. */
    fun delayMinutes(stored: Int?): Int = stored?.takeIf { it in DELAY_CHOICES } ?: DELAY_DEFAULT_MINUTES

    enum class Phase(val id: String) {
        /** Switched off here or by remote config. */
        OFF("off"),

        /** Playback, a profile picker, a PIN or another full-screen step owns the screen. */
        BLOCKED("blocked"),

        /** Counting down to the delay. */
        WAITING("waiting"),
        SHOWING("showing"),

        /** The maximum time has passed: the system screen saver or sleep takes over. */
        HANDED_BACK("handedBack");

        /**
         * While waiting or showing the app keeps the screen on, so ambient can appear before the system screen
         * saver; it lets go at the maximum time and whenever ambient is off or blocked.
         */
        val holdsSystemIdle: Boolean get() = this == WAITING || this == SHOWING
    }

    fun phase(enabled: Boolean, remoteAllowed: Boolean, blocked: Boolean, idleSeconds: Double, delayMinutes: Int): Phase {
        if (!enabled || !remoteAllowed) return Phase.OFF
        if (blocked) return Phase.BLOCKED
        val delay = (delayMinutes(delayMinutes) * 60).toDouble()
        // A clock that moved backwards, or no reading at all, counts as fresh input.
        val idle = if (idleSeconds.isFinite()) max(0.0, idleSeconds) else 0.0
        return when {
            idle < delay -> Phase.WAITING
            idle < delay + MAXIMUM_MINUTES * 60 -> Phase.SHOWING
            else -> Phase.HANDED_BACK
        }
    }

    /** Seconds ambient has been on screen, given how long the shell has been idle. */
    fun shownSeconds(idleSeconds: Double, delayMinutes: Int): Double =
        max(0.0, idleSeconds - delayMinutes(delayMinutes) * 60)

    fun dimLevel(shownSeconds: Double): Double {
        if (!shownSeconds.isFinite() || shownSeconds <= 0) return DIM_LEVELS[0]
        return DIM_LEVELS[min((shownSeconds / DIM_STEP_SECONDS).toInt(), DIM_LEVELS.size - 1)]
    }

    fun slideIndex(shownSeconds: Double, count: Int): Int {
        if (count <= 1 || !shownSeconds.isFinite() || shownSeconds <= 0) return 0
        return (shownSeconds.toInt() / SLIDE_SECONDS) % count
    }

    data class Offset(val x: Double, val y: Double)

    /**
     * Where the picture sits. It glides continuously; with Reduce Motion it holds still for each slide and moves
     * only at the slide change, hidden by the cross-fade.
     */
    fun drift(shownSeconds: Double, reduceMotion: Boolean): Offset {
        if (!shownSeconds.isFinite() || shownSeconds <= 0) return Offset(0.0, 0.0)
        val seconds = if (reduceMotion) floor(shownSeconds / SLIDE_SECONDS) * SLIDE_SECONDS else shownSeconds
        return Offset(DRIFT_X * triangle(seconds / DRIFT_PERIOD_X), DRIFT_Y * triangle(seconds / DRIFT_PERIOD_Y))
    }

    /** 0 at the start of each period, out to 1, back through 0 to -1, and home to 0. */
    private fun triangle(cycles: Double): Double {
        val phase = cycles - floor(cycles)
        return when {
            phase < 0.25 -> 4 * phase
            phase < 0.75 -> 2 - 4 * phase
            else -> 4 * phase - 4
        }
    }

    enum class Press(val id: String) { SELECT("select"), BACK("back"), OTHER("other") }

    enum class PressOutcome(val id: String) {
        /** Ambient is not on screen: the press does what it always does. */
        PASS_THROUGH("passThrough"),

        /** The press only wakes the screen; nothing else happens. */
        DISMISS("dismiss"),

        /** Select on a Continue Watching slide resumes that title. */
        RESUME("resume"),
    }

    fun pressOutcome(phase: Phase, press: Press, resumable: Boolean): PressOutcome = when {
        phase != Phase.SHOWING -> PressOutcome.PASS_THROUGH
        press == Press.SELECT && resumable -> PressOutcome.RESUME
        else -> PressOutcome.DISMISS
    }
}

/** One full-screen picture in the ambient rotation. */
data class AmbientSlide(
    val kind: Kind,
    val id: String,
    val type: String,
    /** The title of the show or film, never an episode title: ambient shows no episode names or stills. */
    val title: String,
    val poster: String?,
    val videoId: String?,
    val resumeSeconds: Double?,
) {
    enum class Kind(val id: String) {
        CONTINUE_WATCHING("continueWatching"),
        AIRING_TODAY("airingToday"),
        WATCHLIST("watchlist"),
        FOR_YOU("forYou"),

        /** No title and no artwork from the viewer's history: the privacy choice, or nothing to show yet. */
        GENERIC("generic"),
    }

    val resumable: Boolean get() = kind == Kind.CONTINUE_WATCHING
    val identity: String get() = "${kind.id}:$type:$id"

    companion object {
        val GENERIC = AmbientSlide(Kind.GENERIC, "generic", "", "", null, null, null)
    }
}

/** Builds the rotation: Continue Watching first, then today's episodes, the watchlist and For You. */
object AmbientFeed {
    data class Candidate(
        val id: String,
        val type: String,
        val title: String,
        val poster: String? = null,
        val videoId: String? = null,
        val resumeSeconds: Double? = null,
    )

    private val LIMITS = mapOf(
        AmbientSlide.Kind.CONTINUE_WATCHING to 6,
        AmbientSlide.Kind.AIRING_TODAY to 4,
        AmbientSlide.Kind.WATCHLIST to 4,
        AmbientSlide.Kind.FOR_YOU to 4,
    )

    /**
     * A Kids profile sees only its own Continue Watching and today's episodes of its own shows, never a watchlist or
     * a recommendation. Generic art, or nothing to show, gives the one generic slide. A movie and a series may share
     * an id, so a title is the pair of type and id; it appears once.
     */
    fun build(
        continueWatching: List<Candidate>,
        airingToday: List<Candidate>,
        watchlist: List<Candidate>,
        forYou: List<Candidate>,
        isKids: Boolean,
        genericArt: Boolean,
    ): List<AmbientSlide> {
        if (genericArt) return listOf(AmbientSlide.GENERIC)
        val sections = buildList {
            add(AmbientSlide.Kind.CONTINUE_WATCHING to continueWatching)
            add(AmbientSlide.Kind.AIRING_TODAY to airingToday)
            if (!isKids) {
                add(AmbientSlide.Kind.WATCHLIST to watchlist)
                add(AmbientSlide.Kind.FOR_YOU to forYou)
            }
        }
        val seen = HashSet<String>()
        val slides = buildList {
            for ((kind, items) in sections) {
                val limit = LIMITS[kind] ?: 0
                var taken = 0
                for (item in items) {
                    if (taken >= limit) break
                    if (item.id.isEmpty() || !seen.add("${item.type}:${item.id}")) continue
                    val resumes = kind == AmbientSlide.Kind.CONTINUE_WATCHING
                    add(
                        AmbientSlide(
                            kind = kind,
                            id = item.id,
                            type = item.type,
                            title = item.title,
                            poster = item.poster,
                            videoId = if (resumes) item.videoId else null,
                            resumeSeconds = if (resumes) item.resumeSeconds else null,
                        ),
                    )
                    taken += 1
                }
            }
        }
        return slides.ifEmpty { listOf(AmbientSlide.GENERIC) }
    }
}
