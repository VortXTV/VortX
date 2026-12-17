package com.vortx.android.player

import java.text.DateFormat
import java.text.DateFormatSymbols
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/**
 * The player time label, the clock and the hold speed pill: pure helpers with no Context, player or saved data.
 * Twins: app/SourcesShared/PlayerTimeLabel.swift (PlayerTimeLabelCore) and webapp/src/lib/playerTimeLabel.ts.
 * All three replay scripts/tests/fixtures/player-time-label-vectors.json, and
 * scripts/tests/test_player_time_label_twins.py checks that they keep the same keys, defaults and copy.
 *
 * The label beside the progress bar cycles Total, Time left and Ends at. Ends at is the wall clock time the
 * title finishes at the current playback rate, so it keeps moving while the player is paused. When the title
 * has a known credits segment ahead, Ends at also says when the credits start.
 */
object PlayerTimeLabel {
    enum class Mode(val storageValue: String) {
        TOTAL("total"),
        REMAINING("remaining"),
        ENDS_AT("endsAt"),
    }

    /**
     * The device-local keys, the same name on every platform. Never synced: the account's playback parser does
     * not know them, so they stay out of SettingsBackup.SYNCABLE_SETTING_TYPES.
     */
    const val KEY_TIME_LABEL_MODE = "vortx.player.timeLabelMode"
    const val KEY_SHOW_CLOCK = "vortx.player.showClock"
    const val KEY_HOLD_SPEED = "vortx.player.holdSpeed"

    val DEFAULT_MODE: Mode = Mode.TOTAL
    const val DEFAULT_SHOW_CLOCK = false
    const val DEFAULT_HOLD_SPEED = 2.0
    val HOLD_SPEED_CHOICES: List<Double> = listOf(1.5, 2.0, 2.5, 3.0)

    /** How close a stored speed must be to a choice to count as that choice. */
    private const val HOLD_SPEED_TOLERANCE = 0.001

    /** The viewer copy, keyed as in the shared vectors file. `{d}` is a spoken duration, `{t}` a clock time and `{s}` a speed. */
    val COPY: Map<String, String> = linkedMapOf(
        "MODE_TOTAL" to "Total",
        "MODE_REMAINING" to "Time left",
        "MODE_ENDS_AT" to "Ends at",
        "TOTAL_A11Y" to "Total time {d}",
        "REMAINING_A11Y" to "Time left {d}",
        "ENDS" to "Ends {t}",
        "ENDS_A11Y" to "Ends at {t}",
        "CREDITS" to "Credits {t}",
        "CREDITS_A11Y" to "Credits start at {t}",
        "CLOCK_A11Y" to "Current time {t}",
        "LABEL_HINT" to "Switches between total time, time left and the time it ends",
        "HOLD_PILL" to "{s}x",
        "HOLD_PILL_A11Y" to "Playing at {s} times speed",
        "SETTING_TIME_LABEL" to "Time label",
        "SETTING_TIME_LABEL_DESCRIPTION" to "What the time beside the progress bar shows. Select the time in the player to switch.",
        "SETTING_CLOCK" to "Show clock",
        "SETTING_CLOCK_DESCRIPTION" to "Shows the time of day in the player controls.",
        "SETTING_HOLD_SPEED" to "Hold to speed up",
        "SETTING_HOLD_SPEED_DESCRIPTION" to "Press and hold the picture to play faster. Let go to return to your speed.",
    )

    /** How the device writes a time of day: 12 or 24 hours, and the locale's day period symbols and their side. */
    data class ClockStyle(val uses24Hour: Boolean, val am: String, val pm: String, val periodBefore: Boolean)

    data class LocalClockTime(val hour: Int, val minute: Int)

    /** A known segment; only `credits` matters here. */
    data class Segment(val kind: String, val start: Double)

    data class Input(
        val mode: Mode,
        val positionSeconds: Double?,
        val durationSeconds: Double?,
        val rate: Double?,
        val nowMs: Long,
        val segments: List<Segment> = emptyList(),
    )

    data class LabelText(val text: String, val accessibility: String, val credits: String?, val creditsAccessibility: String?)

    data class SpokenText(val text: String, val accessibility: String)

    // ---- Stored values ----

    fun parseTimeLabelMode(raw: Any?): Mode = (raw as? String)?.let { stored ->
        Mode.entries.firstOrNull { it.storageValue == stored }
    } ?: DEFAULT_MODE

    fun nextTimeLabelMode(mode: Mode): Mode = Mode.entries[(mode.ordinal + 1) % Mode.entries.size]

    fun parseShowClock(raw: Any?): Boolean = raw as? Boolean ?: DEFAULT_SHOW_CLOCK

    /** A stored number within the tolerance of a choice is that choice; anything else is the default. */
    fun parseHoldSpeed(raw: Any?): Double {
        val value = (raw as? Number)?.toDouble()?.takeIf { it.isFinite() } ?: return DEFAULT_HOLD_SPEED
        return HOLD_SPEED_CHOICES.firstOrNull { abs(value - it) <= HOLD_SPEED_TOLERANCE } ?: DEFAULT_HOLD_SPEED
    }

    // ---- Media time ----

    private fun wholeSeconds(seconds: Double?): Long =
        if (seconds == null || !seconds.isFinite() || seconds <= 0) 0 else floor(seconds).toLong()

    private fun knownDuration(duration: Double?): Double? = duration?.takeIf { it.isFinite() && it > 0 }

    private fun effectiveRate(rate: Double?): Double = rate?.takeIf { it.isFinite() && it > 0 } ?: 1.0

    private fun effectivePosition(position: Double?, duration: Double?): Double {
        val at = max(0.0, position?.takeIf { it.isFinite() } ?: 0.0)
        val known = knownDuration(duration) ?: return at
        return min(at, known)
    }

    private fun twoDigits(value: Long): String = if (value < 10) "0$value" else "$value"

    /** m:ss below an hour, h:mm:ss from an hour. */
    fun formatMediaTime(seconds: Double?): String {
        val s = wholeSeconds(seconds)
        val h = s / 3600
        val m = (s / 60) % 60
        val x = s % 60
        return if (h > 0) "$h:${twoDigits(m)}:${twoDigits(x)}" else "$m:${twoDigits(x)}"
    }

    // Android supplies its current resources. The pure overloads retain the shared English vectors.
    internal class Words(
        val template: (String) -> String,
        val decimalSeparator: Char = '.',
        val unit: (Long, String) -> String,
    ) {
        fun fill(key: String, placeholder: String, value: String): String =
            template(key).replace("{$placeholder}", value)
    }

    internal val english = Words({ COPY.getValue(it) }) { count, word ->
        "$count $word" + if (count == 1L) "" else "s"
    }

    /** A duration a screen reader can say: hours and minutes, or minutes and seconds, or seconds. */
    fun spokenDuration(seconds: Double?): String = spokenDuration(seconds, english)

    private fun spokenDuration(seconds: Double?, words: Words): String {
        val unit = words.unit
        val s = wholeSeconds(seconds)
        val h = s / 3600
        val m = (s / 60) % 60
        val x = s % 60
        return when {
            h > 0 -> unit(h, "hour") + if (m > 0) " " + unit(m, "minute") else ""
            m > 0 -> unit(m, "minute") + if (x > 0) " " + unit(x, "second") else ""
            else -> unit(x, "second")
        }
    }

    /** Whole seconds left: floor(duration) - floor(position), so position plus time left is the total shown. */
    fun remainingSeconds(positionSeconds: Double?, durationSeconds: Double?): Long? {
        val duration = knownDuration(durationSeconds) ?: return null
        return max(0L, floor(duration).toLong() - floor(effectivePosition(positionSeconds, duration)).toLong())
    }

    private fun wallMs(nowMs: Long, mediaSeconds: Double, rate: Double?): Long =
        nowMs + floor(mediaSeconds * 1000 / effectiveRate(rate) + 0.5).toLong()

    /** The epoch millisecond the title ends at the current rate. */
    fun endsAtMs(nowMs: Long, positionSeconds: Double?, durationSeconds: Double?, rate: Double?): Long? {
        val duration = knownDuration(durationSeconds) ?: return null
        return wallMs(nowMs, duration - effectivePosition(positionSeconds, duration), rate)
    }

    /** The earliest credits start after the position and before the end, or null. */
    fun creditsStart(segments: List<Segment>, positionSeconds: Double?, durationSeconds: Double?): Double? {
        val at = effectivePosition(positionSeconds, durationSeconds)
        val end = knownDuration(durationSeconds) ?: Double.POSITIVE_INFINITY
        return segments
            .filter { it.kind == "credits" && it.start.isFinite() && it.start > at && it.start < end }
            .minOfOrNull { it.start }
    }

    /** The epoch millisecond the credits start at the current rate. */
    fun creditsAtMs(nowMs: Long, positionSeconds: Double?, durationSeconds: Double?, rate: Double?, start: Double): Long =
        wallMs(nowMs, start - effectivePosition(positionSeconds, durationSeconds), rate)

    // ---- Clock ----

    /** A wall clock result is shown at the nearest minute. */
    fun displayMinute(epochMs: Long): Long = Math.floorDiv(epochMs + 30_000L, 60_000L) * 60_000L

    /** The current time shows the minute it is in. */
    fun clockMinute(epochMs: Long): Long = Math.floorDiv(epochMs, 60_000L) * 60_000L

    fun formatClock(hour: Int, minute: Int, style: ClockStyle): String {
        val mm = twoDigits(minute.toLong())
        if (style.uses24Hour) return "${twoDigits(hour.toLong())}:$mm"
        val twelve = if (hour % 12 == 0) 12 else hour % 12
        val time = "$twelve:$mm"
        val symbol = if (hour < 12) style.am else style.pm
        if (symbol.isEmpty()) return time
        return if (style.periodBefore) "$symbol $time" else "$time $symbol"
    }

    // ---- Labels ----

    /** The text beside the progress bar for a mode, or null when the duration is unknown (a live stream). */
    fun timeLabel(input: Input, style: ClockStyle, localTime: (Long) -> LocalClockTime): LabelText? =
        timeLabel(input, style, localTime, english)

    internal fun timeLabel(input: Input, style: ClockStyle, localTime: (Long) -> LocalClockTime, words: Words): LabelText? {
        val duration = knownDuration(input.durationSeconds) ?: return null
        fun clockAt(ms: Long): String {
            val local = localTime(displayMinute(ms))
            return formatClock(local.hour, local.minute, style)
        }
        return when (input.mode) {
            Mode.TOTAL -> LabelText(
                text = formatMediaTime(duration),
                accessibility = words.fill("TOTAL_A11Y", "d", spokenDuration(duration, words)),
                credits = null,
                creditsAccessibility = null,
            )
            Mode.REMAINING -> {
                val left = (remainingSeconds(input.positionSeconds, duration) ?: 0L).toDouble()
                LabelText(
                    text = "-" + formatMediaTime(left),
                    accessibility = words.fill("REMAINING_A11Y", "d", spokenDuration(left, words)),
                    credits = null,
                    creditsAccessibility = null,
                )
            }
            Mode.ENDS_AT -> {
                val end = clockAt(endsAtMs(input.nowMs, input.positionSeconds, duration, input.rate) ?: input.nowMs)
                val credits = creditsStart(input.segments, input.positionSeconds, duration)?.let { start ->
                    clockAt(creditsAtMs(input.nowMs, input.positionSeconds, duration, input.rate, start))
                }
                LabelText(
                    text = words.fill("ENDS", "t", end),
                    accessibility = words.fill("ENDS_A11Y", "t", end),
                    credits = credits?.let { words.fill("CREDITS", "t", it) },
                    creditsAccessibility = credits?.let { words.fill("CREDITS_A11Y", "t", it) },
                )
            }
        }
    }

    /** The current time of day for the clock in the player controls. */
    fun clockLabel(nowMs: Long, style: ClockStyle, localTime: (Long) -> LocalClockTime): SpokenText =
        clockLabel(nowMs, style, localTime, english)

    internal fun clockLabel(nowMs: Long, style: ClockStyle, localTime: (Long) -> LocalClockTime, words: Words): SpokenText {
        val local = localTime(clockMinute(nowMs))
        val text = formatClock(local.hour, local.minute, style)
        return SpokenText(text, words.fill("CLOCK_A11Y", "t", text))
    }

    /** The speed without trailing zeros: 2 is "2", 1.5 is "1.5". */
    private fun speedText(speed: Double): String {
        val rounded = Math.round(speed * 1_000_000) / 1_000_000.0
        return if (rounded == floor(rounded) && abs(rounded) < 1e15) rounded.toLong().toString() else rounded.toString()
    }

    /** The pill shown while a hold plays faster. */
    fun holdPill(speed: Double): SpokenText = holdPill(speed, english)

    internal fun holdPill(speed: Double, words: Words): SpokenText {
        val s = speedText(speed).replace('.', words.decimalSeparator)
        return SpokenText(words.fill("HOLD_PILL", "s", s), words.fill("HOLD_PILL_A11Y", "s", s))
    }

    // ---- Device ----

    /**
     * The clock style for a locale. [is24Hour] is the device's own choice (android.text.format.DateFormat
     * .is24HourFormat); the day period symbols and their side of the time come from the locale.
     */
    fun clockStyle(locale: Locale, is24Hour: Boolean): ClockStyle {
        val symbols = DateFormatSymbols.getInstance(locale).amPmStrings
        val pattern = (DateFormat.getTimeInstance(DateFormat.SHORT, locale) as? SimpleDateFormat)?.toPattern().orEmpty()
        val period = pattern.indexOfFirst { it == 'a' || it == 'b' || it == 'B' }
        val hour = pattern.indexOfFirst { it == 'h' || it == 'K' || it == 'H' || it == 'k' }
        return ClockStyle(
            uses24Hour = is24Hour,
            am = symbols.getOrNull(0).orEmpty(),
            pm = symbols.getOrNull(1).orEmpty(),
            periodBefore = period >= 0 && hour >= 0 && period < hour,
        )
    }

    /** The local hour and minute of an epoch millisecond on the device calendar (which is left unchanged). */
    fun deviceLocalTime(epochMs: Long, calendar: Calendar = Calendar.getInstance()): LocalClockTime {
        val at = (calendar.clone() as Calendar).apply { timeInMillis = epochMs }
        return LocalClockTime(at.get(Calendar.HOUR_OF_DAY), at.get(Calendar.MINUTE))
    }
}
