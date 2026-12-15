package com.vortx.android.player

import kotlin.math.abs
import kotlin.math.max

// One game controller map for every VortX app. The shared data lives in scripts/fixtures/controller-actions-v1.json
// and ControllerActionTableTest replays it against this file; Apple (ControllerActionTable.swift) and the web
// (gamepad.ts) replay the same file, so a change here lands on every platform at once.
//
// Everything here is pure: no Android input classes, no UI and no clock. The gamepad branch in
// PlayerKeyboardShortcut.kt turns key codes and trigger axes into these buttons, and the player decides what each
// action does.

/**
 * A controller button, named by position: [A] is the bottom face button, [B] the right one, [X] the left one and
 * [Y] the top one, whatever is printed on them. [UP], [DOWN], [LEFT] and [RIGHT] are the D-pad.
 */
internal enum class ControllerButton(val id: String) {
    A("a"), B("b"), X("x"), Y("y"), L1("l1"), R1("r1"), L2("l2"), R2("r2"),
    START("start"), SELECT("select"), UP("up"), DOWN("down"), LEFT("left"), RIGHT("right");

    val isDirection: Boolean get() = this == UP || this == DOWN || this == LEFT || this == RIGHT
    val isTrigger: Boolean get() = this == L2 || this == R2

    companion object {
        fun fromId(id: String): ControllerButton? = entries.firstOrNull { it.id == id }
    }
}

internal enum class ControllerAction(val id: String, val repeats: Repeat = Repeat.NONE) {
    SELECT("select"),
    BACK("back"),
    MOVE_UP("moveUp", Repeat.NAVIGATION),
    MOVE_DOWN("moveDown", Repeat.NAVIGATION),
    MOVE_LEFT("moveLeft", Repeat.NAVIGATION),
    MOVE_RIGHT("moveRight", Repeat.NAVIGATION),
    PLAY_PAUSE("playPause"),
    SEEK_BACK("seekBack", Repeat.SEEK),
    SEEK_FORWARD("seekForward", Repeat.SEEK),
    PREVIOUS("previous"),
    NEXT("next"),
    SOURCES("sources"),
    TRACKS("tracks"),
    INFO("info");

    /** How the action behaves while its button stays held. */
    enum class Repeat { NONE, NAVIGATION, SEEK }
}

/** Where the controller is being used: anywhere outside the player, or the player itself. */
internal enum class ControllerContext(val id: String) { BROWSE("browse"), PLAYER("player") }

/** The platform whose own input handling decides which buttons VortX may claim. */
internal enum class ControllerPlatform(val id: String) {
    APPLE("apple"),
    APPLE_TV("apple-tv"),
    /** The framework turns A, B, the D-pad and the left stick into centre, back and focus moves. */
    ANDROID("android"),
    WEB("web"),
}

internal object ControllerActionTable {
    /** Device-local switch for the whole controller map. Off until the viewer turns it on. */
    const val SETTING_KEY = "vortx.input.controllerEnabled"
    const val SETTING_DEFAULT = false

    val navigationRepeat = ControllerRepeatSchedule(delayMs = 400, intervalMs = 150)

    fun action(button: ControllerButton, context: ControllerContext): ControllerAction? {
        val inPlayer = context == ControllerContext.PLAYER
        return when (button) {
            ControllerButton.A -> ControllerAction.SELECT
            ControllerButton.B -> ControllerAction.BACK
            ControllerButton.UP -> ControllerAction.MOVE_UP
            ControllerButton.DOWN -> ControllerAction.MOVE_DOWN
            ControllerButton.LEFT -> ControllerAction.MOVE_LEFT
            ControllerButton.RIGHT -> ControllerAction.MOVE_RIGHT
            ControllerButton.X -> ControllerAction.TRACKS.takeIf { inPlayer }
            ControllerButton.Y -> ControllerAction.SOURCES.takeIf { inPlayer }
            ControllerButton.L1 -> ControllerAction.PREVIOUS.takeIf { inPlayer }
            ControllerButton.R1 -> ControllerAction.NEXT.takeIf { inPlayer }
            ControllerButton.L2 -> ControllerAction.SEEK_BACK.takeIf { inPlayer }
            ControllerButton.R2 -> ControllerAction.SEEK_FORWARD.takeIf { inPlayer }
            ControllerButton.START -> ControllerAction.PLAY_PAUSE.takeIf { inPlayer }
            ControllerButton.SELECT -> ControllerAction.INFO.takeIf { inPlayer }
        }
    }

    /** True when the platform already handles this button, so VortX must leave it alone there. */
    fun systemOwns(button: ControllerButton, platform: ControllerPlatform): Boolean = when (platform) {
        ControllerPlatform.APPLE_TV, ControllerPlatform.ANDROID ->
            button == ControllerButton.A || button == ControllerButton.B || button.isDirection
        ControllerPlatform.APPLE, ControllerPlatform.WEB -> false
    }

    fun systemOwnsStick(platform: ControllerPlatform): Boolean =
        platform == ControllerPlatform.APPLE_TV || platform == ControllerPlatform.ANDROID
}

/** A held button acts once at 0 ms, then again at [delayMs] and every [intervalMs] after that. */
internal data class ControllerRepeatSchedule(val delayMs: Long, val intervalMs: Long) {
    /** Hold times in (afterMs, throughMs] at which the button acts. */
    fun times(afterMs: Long, throughMs: Long): List<Long> = buildList {
        if (afterMs < 0 && throughMs >= 0) add(0L)
        if (intervalMs <= 0 || throughMs < delayMs) return@buildList
        val first = if (afterMs < delayMs) 0L else (afterMs - delayMs) / intervalMs + 1
        val last = (throughMs - delayMs) / intervalMs
        for (k in first..last) add(delayMs + k * intervalMs)
    }

    /** The first hold time after [afterMs] at which the button acts again. */
    fun next(afterMs: Long): Long =
        if (afterMs < delayMs || intervalMs <= 0) max(delayMs, 0L)
        else delayMs + ((afterMs - delayMs) / intervalMs + 1) * intervalMs
}

/** Holding a trigger seeks further the longer it is held. The step is the viewer's own seek step setting. */
internal object ControllerSeekAcceleration {
    data class Tier(val heldMs: Long, val multiplier: Int)

    val schedule = ControllerRepeatSchedule(delayMs = 400, intervalMs = 400)
    val tiers = listOf(Tier(0, 1), Tier(2_000, 3), Tier(5_000, 6), Tier(9_000, 12))

    fun multiplier(heldMs: Long): Int = tiers.lastOrNull { it.heldMs <= heldMs }?.multiplier ?: 1

    /** The multiplier of every seek due in (afterMs, throughMs] of holding. */
    fun emissions(afterMs: Long, throughMs: Long): List<Int> = schedule.times(afterMs, throughMs).map(::multiplier)

    fun seconds(stepSeconds: Double, heldMs: Long): Double =
        if (!stepSeconds.isFinite() || stepSeconds <= 0.0) 0.0 else stepSeconds * multiplier(heldMs)
}

/**
 * Turns an analogue value into presses, with a gap between the press and release points so a trigger or stick
 * resting near one point never flickers.
 */
internal class ControllerAnalogGate(val pressAt: Double, val releaseAt: Double) {
    enum class Edge { PRESS, RELEASE }

    var isPressed: Boolean = false
        private set

    fun update(value: Double): Edge? {
        val reading = if (value.isFinite()) value else 0.0
        if (isPressed && reading <= releaseAt) {
            isPressed = false
            return Edge.RELEASE
        }
        if (!isPressed && reading >= pressAt) {
            isPressed = true
            return Edge.PRESS
        }
        return null
    }

    companion object {
        const val TRIGGER_PRESS_AT = 0.5
        const val TRIGGER_RELEASE_AT = 0.3
        const val STICK_PRESS_AT = 0.6
        const val STICK_RELEASE_AT = 0.35

        fun trigger() = ControllerAnalogGate(TRIGGER_PRESS_AT, TRIGGER_RELEASE_AT)
    }
}

internal sealed interface ControllerShoulderTarget {
    data class Chapter(val seconds: Double) : ControllerShoulderTarget
    data object Episode : ControllerShoulderTarget
    data object None : ControllerShoulderTarget
}

/**
 * L1 and R1. With two or more chapters they move between chapters like a disc player: previous restarts the
 * current chapter when more than [RESTART_AFTER_SECONDS] into it (the chrome's chapter buttons do the same).
 * From the first or last chapter, and without chapters, they go to the previous or next episode. Live streams
 * have neither.
 */
internal object ControllerShoulder {
    enum class Direction { PREVIOUS, NEXT }

    const val RESTART_AFTER_SECONDS = 3.0
    /** A seek lands a little before a chapter mark on a keyframe; within this slack it counts as that chapter. */
    const val LANDING_SLACK_SECONDS = 1.0

    fun resolve(
        direction: Direction,
        position: Double,
        chapters: List<Double>,
        hasPreviousEpisode: Boolean,
        hasNextEpisode: Boolean,
        isLive: Boolean,
    ): ControllerShoulderTarget {
        if (isLive) return ControllerShoulderTarget.None
        val marks = normalisedChapters(chapters)
        val at = if (position.isFinite()) max(position, 0.0) else 0.0
        return when (direction) {
            Direction.NEXT -> {
                val start = marks.takeIf { it.size >= 2 }?.firstOrNull { it > at + LANDING_SLACK_SECONDS }
                when {
                    start != null -> ControllerShoulderTarget.Chapter(start)
                    hasNextEpisode -> ControllerShoulderTarget.Episode
                    else -> ControllerShoulderTarget.None
                }
            }
            Direction.PREVIOUS -> {
                if (marks.size >= 2) {
                    val current = marks.indexOfLast { it <= at + LANDING_SLACK_SECONDS }.coerceAtLeast(0)
                    if (at - marks[current] > RESTART_AFTER_SECONDS) return ControllerShoulderTarget.Chapter(marks[current])
                    if (current > 0) return ControllerShoulderTarget.Chapter(marks[current - 1])
                }
                if (hasPreviousEpisode) ControllerShoulderTarget.Episode else ControllerShoulderTarget.None
            }
        }
    }

    /** Sorted, without repeats or values that are not times, starting at 0. */
    fun normalisedChapters(chapters: List<Double>): List<Double> {
        val marks = chapters.filter { it.isFinite() && it >= 0.0 }.distinct().sorted()
        val first = marks.firstOrNull() ?: return emptyList()
        return if (first > 0.0) listOf(0.0) + marks else marks
    }
}

internal data class ControllerInputEvent(
    val atMs: Long,
    val action: ControllerAction,
    val button: ControllerButton,
    /** For a seek, how many seek steps this event jumps. Always 1 for every other action. */
    val multiplier: Int,
    val isRepeat: Boolean,
)

/**
 * Raw controller input in, table actions out. Times are milliseconds from any fixed origin (a KeyEvent's event
 * time works). The owner calls [tick] at [nextRepeatMs] (or later) so held buttons repeat; repeats due at one
 * tick are joined into one event.
 */
internal class ControllerInputState(val platform: ControllerPlatform, context: ControllerContext) {
    private data class Held(
        val button: ControllerButton,
        val action: ControllerAction,
        val pressedAtMs: Long,
        val lastHeldMs: Long,
    )

    var context: ControllerContext = context
        private set

    /** Held inputs by source: a button id, or [STICK] for the left stick. */
    private val held = mutableMapOf<String, Held>()
    private val triggers = mapOf(ControllerButton.L2 to ControllerAnalogGate.trigger(), ControllerButton.R2 to ControllerAnalogGate.trigger())
    private var stickDirection: ControllerButton? = null

    /** A new screen lets go of every held button. A trigger still squeezed must be let go before it acts again. */
    fun setContext(next: ControllerContext) {
        context = next
        held.clear()
        stickDirection = null
    }

    fun press(button: ControllerButton, atMs: Long): List<ControllerInputEvent> {
        if (ControllerActionTable.systemOwns(button, platform)) return emptyList()
        return begin(button.id, button, atMs)
    }

    fun release(button: ControllerButton, atMs: Long): List<ControllerInputEvent> {
        held.remove(button.id)
        return emptyList()
    }

    /** An analogue trigger value from 0 to 1. Only L2 and R2 are analogue. */
    fun analog(button: ControllerButton, value: Double, atMs: Long): List<ControllerInputEvent> {
        val gate = triggers[button] ?: return emptyList()
        return when (gate.update(value)) {
            ControllerAnalogGate.Edge.PRESS -> press(button, atMs)
            ControllerAnalogGate.Edge.RELEASE -> release(button, atMs)
            null -> emptyList()
        }
    }

    /** The left stick, x to the right and y downwards, each from -1 to 1. It acts as the D-pad. */
    fun stick(x: Double, y: Double, atMs: Long): List<ControllerInputEvent> {
        if (ControllerActionTable.systemOwnsStick(platform)) return emptyList()
        val sx = if (x.isFinite()) x else 0.0
        val sy = if (y.isFinite()) y else 0.0
        stickDirection?.let { direction ->
            if (along(direction, sx, sy) > ControllerAnalogGate.STICK_RELEASE_AT) return emptyList()
            stickDirection = null
            held.remove(STICK)
        }
        if (max(abs(sx), abs(sy)) < ControllerAnalogGate.STICK_PRESS_AT) return emptyList()
        val direction = if (abs(sx) > abs(sy)) {
            if (sx > 0) ControllerButton.RIGHT else ControllerButton.LEFT
        } else {
            if (sy > 0) ControllerButton.DOWN else ControllerButton.UP
        }
        stickDirection = direction
        return begin(STICK, direction, atMs)
    }

    fun tick(atMs: Long): List<ControllerInputEvent> = buildList {
        for (source in ORDER) {
            val entry = held[source] ?: continue
            val heldMs = atMs - entry.pressedAtMs
            val due = when (entry.action.repeats) {
                ControllerAction.Repeat.NONE -> continue
                ControllerAction.Repeat.NAVIGATION -> ControllerActionTable.navigationRepeat.times(entry.lastHeldMs, heldMs)
                ControllerAction.Repeat.SEEK -> ControllerSeekAcceleration.schedule.times(entry.lastHeldMs, heldMs)
            }
            val latest = due.lastOrNull() ?: continue
            val multiplier = if (entry.action.repeats == ControllerAction.Repeat.SEEK) {
                due.sumOf(ControllerSeekAcceleration::multiplier)
            } else {
                1
            }
            held[source] = entry.copy(lastHeldMs = latest)
            add(ControllerInputEvent(atMs, entry.action, entry.button, multiplier, isRepeat = true))
        }
    }

    /** When the soonest held button is due to act again, or null when nothing held repeats. */
    val nextRepeatMs: Long?
        get() = held.values.mapNotNull { entry ->
            when (entry.action.repeats) {
                ControllerAction.Repeat.NONE -> null
                ControllerAction.Repeat.NAVIGATION -> entry.pressedAtMs + ControllerActionTable.navigationRepeat.next(entry.lastHeldMs)
                ControllerAction.Repeat.SEEK -> entry.pressedAtMs + ControllerSeekAcceleration.schedule.next(entry.lastHeldMs)
            }
        }.minOrNull()

    private fun begin(source: String, button: ControllerButton, atMs: Long): List<ControllerInputEvent> {
        if (source in held) return emptyList()
        val action = ControllerActionTable.action(button, context) ?: return emptyList()
        held[source] = Held(button, action, atMs, lastHeldMs = 0)
        return listOf(ControllerInputEvent(atMs, action, button, multiplier = 1, isRepeat = false))
    }

    private companion object {
        const val STICK = "stick"
        val ORDER = ControllerButton.entries.map { it.id } + STICK

        fun along(direction: ControllerButton, x: Double, y: Double): Double = when (direction) {
            ControllerButton.RIGHT -> x
            ControllerButton.LEFT -> -x
            ControllerButton.DOWN -> y
            ControllerButton.UP -> -y
            else -> 0.0
        }
    }
}

/** The printed look of a controller family. */
internal enum class ControllerGlyphFamily(val id: String) {
    XBOX("xbox"), DUALSENSE("dualsense"), DUALSHOCK("dualshock"), NINTENDO("nintendo"), GENERIC("generic");

    companion object {
        private const val MICROSOFT = 0x045E
        private const val SONY = 0x054C
        private const val NINTENDO_VENDOR = 0x057E
        private val DUALSENSE_PRODUCTS = setOf(0x0CE6, 0x0DF2)

        /** The family for an InputDevice's USB vendor and product ids. */
        fun forUsbDevice(vendorId: Int, productId: Int): ControllerGlyphFamily = when (vendorId) {
            MICROSOFT -> XBOX
            SONY -> if (productId in DUALSENSE_PRODUCTS) DUALSENSE else DUALSHOCK
            NINTENDO_VENDOR -> NINTENDO
            else -> GENERIC
        }
    }
}

/** What is printed on a button ([label]) and what TalkBack reads ([spoken]). */
internal data class ControllerGlyph(val label: String, val spoken: String)

internal object ControllerGlyphs {
    fun glyph(button: ControllerButton, family: ControllerGlyphFamily): ControllerGlyph =
        DIRECTIONS[button] ?: FAMILIES.getValue(family).getValue(button)

    private fun face(label: String) = ControllerGlyph(label, "$label button")

    private val DIRECTIONS = mapOf(
        ControllerButton.UP to ControllerGlyph("Up", "D-pad up"),
        ControllerButton.DOWN to ControllerGlyph("Down", "D-pad down"),
        ControllerButton.LEFT to ControllerGlyph("Left", "D-pad left"),
        ControllerButton.RIGHT to ControllerGlyph("Right", "D-pad right"),
    )

    private val PLAYSTATION = mapOf(
        ControllerButton.A to face("Cross"),
        ControllerButton.B to face("Circle"),
        ControllerButton.X to face("Square"),
        ControllerButton.Y to face("Triangle"),
        ControllerButton.L1 to face("L1"),
        ControllerButton.R1 to face("R1"),
        ControllerButton.L2 to face("L2"),
        ControllerButton.R2 to face("R2"),
        ControllerButton.START to face("Options"),
    )

    private val FAMILIES: Map<ControllerGlyphFamily, Map<ControllerButton, ControllerGlyph>> = mapOf(
        ControllerGlyphFamily.XBOX to mapOf(
            ControllerButton.A to face("A"),
            ControllerButton.B to face("B"),
            ControllerButton.X to face("X"),
            ControllerButton.Y to face("Y"),
            ControllerButton.L1 to ControllerGlyph("LB", "Left bumper"),
            ControllerButton.R1 to ControllerGlyph("RB", "Right bumper"),
            ControllerButton.L2 to ControllerGlyph("LT", "Left trigger"),
            ControllerButton.R2 to ControllerGlyph("RT", "Right trigger"),
            ControllerButton.START to face("Menu"),
            ControllerButton.SELECT to face("View"),
        ),
        ControllerGlyphFamily.DUALSENSE to PLAYSTATION + (ControllerButton.SELECT to face("Create")),
        ControllerGlyphFamily.DUALSHOCK to PLAYSTATION + (ControllerButton.SELECT to face("Share")),
        ControllerGlyphFamily.NINTENDO to mapOf(
            ControllerButton.A to face("B"),
            ControllerButton.B to face("A"),
            ControllerButton.X to face("Y"),
            ControllerButton.Y to face("X"),
            ControllerButton.L1 to face("L"),
            ControllerButton.R1 to face("R"),
            ControllerButton.L2 to face("ZL"),
            ControllerButton.R2 to face("ZR"),
            ControllerButton.START to ControllerGlyph("+", "Plus button"),
            ControllerButton.SELECT to ControllerGlyph("-", "Minus button"),
        ),
        ControllerGlyphFamily.GENERIC to mapOf(
            ControllerButton.A to face("A"),
            ControllerButton.B to face("B"),
            ControllerButton.X to face("X"),
            ControllerButton.Y to face("Y"),
            ControllerButton.L1 to face("L1"),
            ControllerButton.R1 to face("R1"),
            ControllerButton.L2 to face("L2"),
            ControllerButton.R2 to face("R2"),
            ControllerButton.START to face("Start"),
            ControllerButton.SELECT to face("Select"),
        ),
    )
}
