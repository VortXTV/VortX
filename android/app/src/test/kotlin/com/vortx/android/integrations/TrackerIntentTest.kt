package com.vortx.android.integrations

import com.vortx.android.engine.OHJson
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TrackerIntentTest {
    private fun result(text: String) = OHJson.Obj(text.toByteArray())

    @Test fun onlyExactDecisionsForThisEventAreUsable() {
        val point = TrackerPosition(79999, 100000)
        val decision = trackerIntent(TrackerCall.STOP, point) { input ->
            assertEquals(setOf("event", "positionMs", "durationMs", "watchedAtPermille"), input.keys().asSequence().toSet())
            assertEquals("stop", input.getString("event"))
            assertEquals(79999L, input.getLong("positionMs"))
            assertEquals(100000L, input.getLong("durationMs"))
            assertEquals(800, input.getInt("watchedAtPermille"))
            result("""{"action":"stop","progressPermille":799,"watched":false}""")
        }
        assertTrue(decision.fromTrial)
        assertFalse(decision.watched)
        assertEquals(79.999, point.percent, 0.00001)
        for (bad in listOf(
            """{"action":"stop","progressPermille":799,"watched":true}""",
            """{"action":"stop","progressPermille":799,"watched":"false"}""",
            """{"action":"stop","progressPermille":800,"watched":false}""",
            """{"action":"start","progressPermille":799}""",
            """{"action":"stop","progressPermille":799,"watched":false,"retry":true}""",
            """{"action":"stop","progressPermille":799.0,"watched":false}""",
            """{"action":"stop","progressPermille":799}""",
            """{"action":"none"}""",
        )) {
            val fallback = trackerIntent(TrackerCall.STOP, point) { result(bad) }
            assertFalse(fallback.fromTrial)
            assertFalse(fallback.watched)
            assertEquals(TrackerCall.STOP, fallback.action)
        }
    }

    @Test fun inconsistentIntegerReceiptFallsBackEvenWhenTheHostClockRoundsAcrossTheThreshold() {
        val point = TrackerPosition(7_199_999_999_999_199L, 8_999_999_999_999_000L)
        val host = trackerIntent(TrackerCall.STOP, point)
        assertEquals(80.0, point.percent, 0.0)
        for (watched in listOf(false, true)) {
            val answer = trackerIntent(TrackerCall.STOP, point) {
                result("""{"action":"stop","progressPermille":799,"watched":$watched}""")
            }
            assertEquals(host, answer)
        }
    }

    @Test fun absentTrialFailureOrInvalidDurationNeverChangesProviderPolicy() {
        val threshold = TrackerPosition(80, 100)
        assertTrue(trackerIntent(TrackerCall.STOP, threshold).watched)
        assertFalse(trackerIntent(TrackerCall.PAUSE, threshold).watched)
        assertFalse(trackerIntent(TrackerCall.STOP, threshold) { null }.fromTrial)
        assertTrue(trackerIntent(TrackerCall.STOP, threshold) { error("no engine") }.watched)
        assertTrue(trackerIntent(TrackerCall.STOP, threshold) {
            result("""{"action":"stop","progressPermille":800,"watched":true}""")
        }.fromTrial)
        val pause = trackerIntent(TrackerCall.PAUSE, TrackerPosition(101, 100)) {
            result("""{"action":"pause","progressPermille":1000}""")
        }
        assertTrue(pause.fromTrial)
        assertFalse(pause.watched)
        for (point in listOf(TrackerPosition(1, 0), TrackerPosition(-1, 100), TrackerPosition(1, Long.MAX_VALUE))) {
            val fallback = trackerIntent(TrackerCall.STOP, point) { throw AssertionError("invalid sample escaped") }
            assertFalse(fallback.watched)
            assertFalse(fallback.fromTrial)
        }
    }
}
