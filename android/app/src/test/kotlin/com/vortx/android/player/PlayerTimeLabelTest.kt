package com.vortx.android.player

import java.io.File
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Replays the shared player time label vectors (scripts/tests/fixtures/player-time-label-vectors.json) against
 * the Android helper. The same file is replayed by the Apple and web tests, so the three apps show the same
 * label, clock and hold speed pill for the same moment.
 */
class PlayerTimeLabelTest {
    private val vectors = JSONObject(sharedFixture("player-time-label-vectors.json").readText())

    @Test fun theVectorsFileIsTheOneThisTwinReads() {
        assertEquals("vortx.player-time-label.vectors", vectors.getString("schema"))
        assertEquals(1, vectors.getInt("version"))
    }

    @Test fun keysDefaultsAndChoicesMatchTheSharedFile() {
        val keys = vectors.getJSONObject("keys")
        val mode = keys.getJSONObject("timeLabelMode")
        val clock = keys.getJSONObject("showClock")
        val speed = keys.getJSONObject("holdSpeed")
        assertEquals(mode.getString("native"), PlayerTimeLabel.KEY_TIME_LABEL_MODE)
        assertEquals(clock.getString("native"), PlayerTimeLabel.KEY_SHOW_CLOCK)
        assertEquals(speed.getString("native"), PlayerTimeLabel.KEY_HOLD_SPEED)
        assertEquals(strings(mode.getJSONArray("values")), PlayerTimeLabel.Mode.entries.map { it.storageValue })
        assertEquals(mode.getString("default"), PlayerTimeLabel.DEFAULT_MODE.storageValue)
        assertEquals(clock.getBoolean("default"), PlayerTimeLabel.DEFAULT_SHOW_CLOCK)
        assertEquals(speed.getDouble("default"), PlayerTimeLabel.DEFAULT_HOLD_SPEED, 0.0)
        assertEquals(doubles(speed.getJSONArray("choices")), PlayerTimeLabel.HOLD_SPEED_CHOICES)
    }

    @Test fun theViewerCopyMatchesTheSharedFileWordForWord() {
        val copy = vectors.getJSONObject("copy")
        val shared = copy.keys().asSequence().associateWith { copy.getString(it) }
        assertEquals(shared, PlayerTimeLabel.COPY)
    }

    @Test fun storedValuesKeepOnlyAKnownModeARealBooleanAndAListedSpeed() {
        each("parseMode") { v, id -> assertEquals(id, v.getString("mode"), PlayerTimeLabel.parseTimeLabelMode(raw(v)).storageValue) }
        each("nextMode") { v, id ->
            val mode = PlayerTimeLabel.Mode.entries.first { it.storageValue == v.getString("mode") }
            assertEquals(id, v.getString("next"), PlayerTimeLabel.nextTimeLabelMode(mode).storageValue)
        }
        each("parseShowClock") { v, id -> assertEquals(id, v.getBoolean("showClock"), PlayerTimeLabel.parseShowClock(raw(v))) }
        each("parseHoldSpeed") { v, id -> assertEquals(id, v.getDouble("holdSpeed"), PlayerTimeLabel.parseHoldSpeed(raw(v)), 0.0) }
        assertEquals(2.0, PlayerTimeLabel.parseHoldSpeed(Double.NaN), 0.0)
        assertEquals(2.0, PlayerTimeLabel.parseHoldSpeed(Double.POSITIVE_INFINITY), 0.0)
        assertEquals("a stored float keeps its choice", 1.5, PlayerTimeLabel.parseHoldSpeed(1.5f), 0.0)
    }

    @Test fun mediaTimeAndItsSpokenForm() {
        each("formatMediaTime") { v, id -> assertEquals(id, v.getString("text"), PlayerTimeLabel.formatMediaTime(optDouble(v, "seconds"))) }
        each("spokenDuration") { v, id -> assertEquals(id, v.getString("text"), PlayerTimeLabel.spokenDuration(optDouble(v, "seconds"))) }
        assertEquals("0:00", PlayerTimeLabel.formatMediaTime(Double.NaN))
        assertEquals("0:00", PlayerTimeLabel.formatMediaTime(Double.POSITIVE_INFINITY))
    }

    @Test fun timeLeftAddsUpWithThePositionToTheTotalShown() {
        each("remainingSeconds") { v, id ->
            val expected = if (v.isNull("remainingSeconds")) null else v.getLong("remainingSeconds")
            assertEquals(id, expected, PlayerTimeLabel.remainingSeconds(optDouble(v, "positionSeconds"), optDouble(v, "durationSeconds")))
        }
        assertNull("a live stream has no time left", PlayerTimeLabel.remainingSeconds(10.0, Double.POSITIVE_INFINITY))
    }

    @Test fun endsAtFollowsThePlaybackRateAndMovesWithTheClockPausedOrNot() {
        each("endsAtMs") { v, id ->
            val expected = if (v.isNull("endsAtMs")) null else v.getLong("endsAtMs")
            val got = PlayerTimeLabel.endsAtMs(v.getLong("nowMs"), optDouble(v, "positionSeconds"), optDouble(v, "durationSeconds"), optDouble(v, "rate"))
            assertEquals(id, expected, got)
        }
    }

    @Test fun theNextCreditsStartAfterThePositionWithinTheTitle() {
        each("creditsStart") { v, id ->
            val got = PlayerTimeLabel.creditsStart(segments(v.getJSONArray("segments")), optDouble(v, "positionSeconds"), optDouble(v, "durationSeconds"))
            assertEquals(id, optDouble(v, "creditsStart"), got)
        }
    }

    @Test fun theClockShows12Or24HoursWithTheLocalesOwnAmAndPm() {
        each("formatClock") { v, id ->
            assertEquals(id, v.getString("text"), PlayerTimeLabel.formatClock(v.getInt("hour"), v.getInt("minute"), style(v.getJSONObject("clock"))))
        }
    }

    @Test fun theLabelForEachModeWithTheCreditsTimeInEndsAt() {
        each("label") { v, id ->
            val input = PlayerTimeLabel.Input(
                mode = PlayerTimeLabel.Mode.entries.first { it.storageValue == v.getString("mode") },
                positionSeconds = optDouble(v, "positionSeconds"),
                durationSeconds = optDouble(v, "durationSeconds"),
                rate = optDouble(v, "rate"),
                nowMs = v.getLong("nowMs"),
                segments = segments(v.getJSONArray("segments")),
            )
            val expected = if (v.isNull("label")) null else v.getJSONObject("label").let { l ->
                PlayerTimeLabel.LabelText(
                    text = l.getString("text"),
                    accessibility = l.getString("accessibility"),
                    credits = if (l.isNull("credits")) null else l.getString("credits"),
                    creditsAccessibility = if (l.isNull("creditsAccessibility")) null else l.getString("creditsAccessibility"),
                )
            }
            assertEquals(id, expected, PlayerTimeLabel.timeLabel(input, style(v.getJSONObject("clock")), atOffset(v.getLong("utcOffsetMinutes"))))
        }
    }

    @Test fun theCurrentTimeClockAndTheHoldSpeedPill() {
        each("clock") { v, id ->
            val got = PlayerTimeLabel.clockLabel(v.getLong("nowMs"), style(v.getJSONObject("clock")), atOffset(v.getLong("utcOffsetMinutes")))
            assertEquals(id, PlayerTimeLabel.SpokenText(v.getString("text"), v.getString("accessibility")), got)
        }
        each("holdPill") { v, id ->
            assertEquals(id, PlayerTimeLabel.SpokenText(v.getString("text"), v.getString("accessibility")), PlayerTimeLabel.holdPill(v.getDouble("speed")))
        }
    }

    @Test fun theDeviceClockStyleComesFromTheLocale() {
        val american = PlayerTimeLabel.clockStyle(Locale.US, is24Hour = false)
        assertEquals(PlayerTimeLabel.ClockStyle(uses24Hour = false, am = "AM", pm = "PM", periodBefore = false), american)
        assertTrue(PlayerTimeLabel.clockStyle(Locale.UK, is24Hour = true).uses24Hour)
        val korean = PlayerTimeLabel.clockStyle(Locale.KOREA, is24Hour = false)
        assertFalse(korean.uses24Hour)
        assertTrue("Korean puts the day period before the time", korean.periodBefore)
        assertNotEquals(korean.am, korean.pm)
        // The device's own 12 or 24 hour choice is passed in, so the shared locales check the side of the period.
        each("clockStyle") { v, id ->
            val twelveHour = !v.getBoolean("uses24Hour")
            val style = PlayerTimeLabel.clockStyle(Locale.forLanguageTag(v.getString("locale")), is24Hour = !twelveHour)
            if (!v.isNull("periodBefore")) assertEquals("$id period side", v.getBoolean("periodBefore"), style.periodBefore)
            if (twelveHour) assertTrue("$id distinct symbols", style.am.isNotEmpty() && style.am != style.pm)
        }
    }

    @Test fun theDeviceLocalTimeReadsTheDeviceCalendar() {
        val calendar = Calendar.getInstance(TimeZone.getTimeZone("GMT+05:30"))
        // 2026-12-13 21:07:30 UTC is 02:37 the next morning at UTC+5:30.
        assertEquals(PlayerTimeLabel.LocalClockTime(2, 37), PlayerTimeLabel.deviceLocalTime(1_797_196_050_000L, calendar))
    }

    private fun each(group: String, body: (JSONObject, String) -> Unit) {
        val items = vectors.getJSONArray(group)
        assertTrue("$group has vectors", items.length() > 0)
        for (index in 0 until items.length()) {
            val vector = items.getJSONObject(index)
            body(vector, vector.optString("id", "$group[$index]"))
        }
    }

    private fun raw(vector: JSONObject): Any? = vector.opt("raw").takeUnless { it == null || it == JSONObject.NULL }

    private fun optDouble(vector: JSONObject, key: String): Double? = if (vector.isNull(key)) null else vector.getDouble(key)

    private fun strings(array: JSONArray): List<String> = (0 until array.length()).map(array::getString)

    private fun doubles(array: JSONArray): List<Double> = (0 until array.length()).map(array::getDouble)

    private fun segments(array: JSONArray): List<PlayerTimeLabel.Segment> = (0 until array.length()).map {
        val segment = array.getJSONObject(it)
        PlayerTimeLabel.Segment(segment.getString("kind"), segment.getDouble("start"))
    }

    private fun style(clock: JSONObject) = PlayerTimeLabel.ClockStyle(
        uses24Hour = clock.getBoolean("uses24Hour"),
        am = clock.getString("am"),
        pm = clock.getString("pm"),
        periodBefore = clock.getBoolean("periodBefore"),
    )

    /** The vectors' fixed UTC offset clock: minutes past midnight, wrapped mathematically. */
    private fun atOffset(offset: Long): (Long) -> PlayerTimeLabel.LocalClockTime = { ms ->
        val minuteOfDay = Math.floorMod(Math.floorDiv(ms, 60_000L) + offset, 1440L)
        PlayerTimeLabel.LocalClockTime((minuteOfDay / 60).toInt(), (minuteOfDay % 60).toInt())
    }

    private companion object {
        /** The shared fixtures live at the repository root; Gradle runs unit tests from the module directory. */
        fun sharedFixture(name: String): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/tests/fixtures/$name") }
                .firstOrNull(File::isFile) ?: error("Shared player time label fixture $name is unavailable")
        }
    }
}
