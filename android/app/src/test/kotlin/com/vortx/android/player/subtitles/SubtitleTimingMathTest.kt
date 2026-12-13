package com.vortx.android.player.subtitles

import com.vortx.android.player.subtitles.SubtitleTimingFixtures.keyNames
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Replays the shared subtitle timing vectors (scripts/tests/fixtures/subtitle-timing-vectors.json) against
 * the Android math. The same file is replayed by the Apple and web tests, so the three apps cannot drift.
 */
class SubtitleTimingMathTest {
    private val vectors = SubtitleTimingFixtures.vectors
    private val tolerance = vectors.getJSONObject("conventions").getDouble("secondsTolerance")

    @Test fun everyVectorGroupHasAnAndroidOwner() {
        val metadata = setOf("schema", "version", "contract", "conventions", "vocabulary", "requiredCoverage")
        val groups = vectors.keyNames() - metadata
        // Pure math is replayed here; SubtitleMountLedgerTest replays the ledger, SubtitleTimingMachineTest
        // the timing page and the transition table, and SubtitleTimingToolsTest the two hand tools' event
        // sequences. A new group needs an owner.
        val stateGroups = setOf("mountLedger", "timingPage", "transitions")
        val toolGroups = setOf("lineTool", "earTool", "lineSearchKey", "lineSearch")
        assertEquals(MATH_GROUPS + stateGroups + toolGroups, groups)
        MATH_GROUPS.forEach { assertTrue("$it has vectors", vectors.getJSONArray(it).length() > 0) }
    }

    @Test fun delayTenthsAndTextFollowTheConventions() = each("formatDelay") { vector, id ->
        assertEquals(id, vector.getLong("tenths"), SubtitleTimingMath.toTenths(vector.getLong("ms")))
        assertEquals(id, vector.getString("text"), SubtitleTimingMath.formatTenths(vector.getLong("tenths")))
    }

    @Test fun lineAnchorHandVectors() = each("lineAnchorHand") { vector, id ->
        val paused = vector.getLong("pausedAtMs")
        val cueStart = vector.getLong("cueShownStartMs")
        val current = vector.getDouble("currentHandSeconds")
        val result = SubtitleTimingMath.lineAnchorHandResult(paused, cueStart, current)
        assertHand(id, vector.getJSONObject("expected"), result)
        assertSameHand(id, result, SubtitleTimingMath.lineAnchorHand(paused, cueStart, current))
    }

    @Test fun earHandVectors() = each("earHand") { vector, id ->
        val heard = vector.getLong("heardAtMs")
        val seen = vector.getLong("seenAtMs")
        val current = vector.getDouble("currentHandSeconds")
        val result = SubtitleTimingMath.earHandResult(heard, seen, current)
        assertHand(id, vector.getJSONObject("expected"), result)
        assertSameHand(id, result, SubtitleTimingMath.earHand(heard, seen, current))
    }

    @Test fun twoAnchorRatioVectors() = each("ratio") { vector, id ->
        val actual = SubtitleTimingMath.ratio(anchor(vector.getJSONObject("first")), anchor(vector.getJSONObject("second")))
        assertEquals(id, vector.opt("expected").takeUnless { it == JSONObject.NULL }, actual?.id)
    }

    @Test fun cueRetimingVectors() = each("retime") { vector, id ->
        val ratio = SubtitleFrameRatio.fromId(vector.getString("ratio")) ?: error("$id names an unknown ratio")
        assertEquals(id, cuesOrNull(vector.opt("expected")), SubtitleTimingMath.retimed(cues(vector.getJSONArray("cues")), ratio))
    }

    @Test fun srtOutputVectors() = each("srt") { vector, id ->
        val expected = vector.opt("expected").takeUnless { it == JSONObject.NULL }
        assertEquals(id, expected, SubtitleTimingMath.srt(cues(vector.getJSONArray("cues")))?.toString(Charsets.UTF_8))
    }

    @Test fun observedCorrectionVectors() = each("observedCorrection") { vector, id ->
        val returned = cues(vector.getJSONArray("returned")).map { SubtitleReferenceQuery.RetimedCue(it.startMs, it.endMs, it.text) }
        val actual = SubtitleTimingMath.observedCorrection(cues(vector.getJSONArray("sent")), returned, vector.getInt("confidence"))
        val expected = vector.getJSONObject("expected")
        assertEquals("$id foldable", expected.getBoolean("foldable"), actual.foldable)
        assertEquals("$id confidence", expected.getInt("confidence"), actual.confidence)
        // Unequal counts and an empty list pin only foldable and confidence: nothing was measured, so this app
        // keeps no number at all and never borrows the engine's own offset or rate (design decision 2).
        if (expected.has("shiftMs")) {
            assertTrue("$id measured", actual.measured)
            assertEquals("$id shiftMs", expected.getLong("shiftMs"), actual.shiftMs)
            assertEquals("$id ratePpm", expected.getInt("ratePpm"), actual.ratePpm)
            assertEquals("$id spreadMs", expected.getLong("spreadMs"), actual.spreadMs)
        } else {
            assertEquals("$id unmeasured", SubtitleCorrectionSummary.unmeasured(expected.getInt("confidence")), actual)
        }
    }

    @Test fun lineWindowVectors() = each("lineWindow") { vector, id ->
        val actual = SubtitleTimingMath.lineWindow(cues(vector.getJSONArray("cues")), vector.getLong("aroundShownMs"),
            vector.getDouble("handSeconds"))
        val expected = vector.getJSONObject("expected")
        val nearest = expected.opt("nearest").takeUnless { it == JSONObject.NULL } as Int?
        assertEquals(id, SubtitleTimingMath.LineWindow(expected.getInt("start"), expected.getInt("end"), nearest), actual)
    }

    @Test fun lineWindowEdgeCasesKeepTheirOutputs() {
        val every10s = (0 until 40).map { TimedCue(it * 10_000L, it * 10_000L + 2_000, "line $it") }
        fun window(cues: List<TimedCue>, around: Long, hand: Double = 0.0) = SubtitleTimingMath.lineWindow(cues, around, hand)
        // An empty list has no range and no nearest line.
        assertEquals(SubtitleTimingMath.LineWindow(0, 0, null), window(emptyList(), 0))
        // No line within the window: an empty range at 0, and the nearest line still named.
        assertEquals(SubtitleTimingMath.LineWindow(0, 0, 39), window(every10s, 2_000_000))
        assertEquals(SubtitleTimingMath.LineWindow(0, 0, 0), window(listOf(TimedCue(0, 1_000, "only")), 5_000_000))
        // Lines before and after the window stay out of it: 110 s to 290 s around a pause at 200 s.
        assertEquals(SubtitleTimingMath.LineWindow(11, 30, 20), window(every10s, 200_000))
        // A single line inside the window.
        assertEquals(SubtitleTimingMath.LineWindow(0, 1, 0), window(listOf(TimedCue(100_000, 101_000, "one")), 100_000))
        // The window edge is inclusive: exactly 90 s away is in, one millisecond further is out.
        val edge = listOf(TimedCue(9_999, 10_500, "out"), TimedCue(10_000, 10_500, "in"))
        assertEquals(SubtitleTimingMath.LineWindow(1, 2, 1), window(edge, 100_000))
        // The earlier line wins a tie: both are 250 ms from the pause less the reaction allowance.
        val tie = listOf(TimedCue(0, 100, "a"), TimedCue(500, 600, "b"))
        assertEquals(SubtitleTimingMath.LineWindow(0, 2, 0), window(tie, 500))
        // The hand value moves every shown start, either way; a value that is not finite counts as none.
        assertEquals(SubtitleTimingMath.LineWindow(11, 29, 20), window(every10s, 200_000, 1.5))
        assertEquals(SubtitleTimingMath.LineWindow(12, 30, 20), window(every10s, 200_000, -5.0))
        assertEquals(SubtitleTimingMath.LineWindow(11, 30, 20), window(every10s, 200_000, Double.NaN))
        assertEquals(SubtitleTimingMath.LineWindow(11, 30, 20), window(every10s, 200_000, Double.POSITIVE_INFINITY))
        // Out of order lines: the range runs from the first line inside to the last one inside.
        val unordered = listOf(TimedCue(100_000, 101_000, "in"), TimedCue(1_000_000, 1_001_000, "out"), TimedCue(150_000, 151_000, "in"))
        assertEquals(SubtitleTimingMath.LineWindow(0, 3, 0), window(unordered, 120_000))
    }

    @Test fun outOfRangeInputsAreRefusedInsteadOfOverflowing() {
        val huge = listOf(TimedCue(Long.MAX_VALUE / 2, Long.MAX_VALUE / 2 + 1, "far"))
        SubtitleFrameRatio.entries.forEach { assertNull(it.id, SubtitleTimingMath.retimed(huge, it)) }
        assertNull(SubtitleTimingMath.srt(huge))
        assertNull(SubtitleTimingMath.lineAnchorHand(600_000, 590_000, Double.NaN))
        assertNull(SubtitleTimingMath.earHand(10_000, 10_500, Double.POSITIVE_INFINITY))
        assertNull(SubtitleFrameRatio.fromId("r30_25"))
        val sent = listOf(TimedCue(0, 1_000, "a"), TimedCue(Long.MAX_VALUE / 2, Long.MAX_VALUE / 2 + 1, "b"))
        val returned = listOf(SubtitleReferenceQuery.RetimedCue(0, 1_000, "a"), SubtitleReferenceQuery.RetimedCue(Long.MIN_VALUE / 2, 1, "b"))
        val summary = SubtitleTimingMath.observedCorrection(sent, returned, 900)
        assertEquals(SubtitleCorrectionSummary.unmeasured(900), summary)
    }

    private fun each(group: String, check: (JSONObject, String) -> Unit) {
        val list = vectors.getJSONArray(group)
        assertTrue("$group has vectors", list.length() > 0)
        for (index in 0 until list.length()) {
            val vector = list.getJSONObject(index)
            check(vector, "$group ${vector.getString("id")}")
        }
    }

    private fun assertHand(id: String, expected: JSONObject, actual: SubtitleTimingMath.HandResult) {
        if (expected.has("refused")) {
            assertEquals(id, expected.getString("refused"), (actual as? SubtitleTimingMath.HandResult.Refused)?.reason?.noticeId)
            return
        }
        val accepted = actual as? SubtitleTimingMath.HandResult.Accepted ?: error("$id refused: $actual")
        assertEquals(id, expected.getDouble("handSeconds"), accepted.handSeconds, tolerance)
    }

    private fun assertSameHand(id: String, result: SubtitleTimingMath.HandResult, plain: Double?) =
        assertEquals("$id nullable form", (result as? SubtitleTimingMath.HandResult.Accepted)?.handSeconds, plain)

    private fun anchor(row: JSONObject) = SubtitleTimingMath.Anchor(row.getLong("videoMs"), row.getLong("cueMs"))

    private fun cues(rows: JSONArray): List<TimedCue> = (0 until rows.length()).map { index ->
        rows.getJSONObject(index).let { TimedCue(it.getLong("startMs"), it.getLong("endMs"), it.getString("text")) }
    }

    private fun cuesOrNull(value: Any?): List<TimedCue>? = (value as? JSONArray)?.let(::cues)

    private companion object {
        val MATH_GROUPS = setOf("formatDelay", "lineAnchorHand", "earHand", "ratio", "retime", "srt", "observedCorrection", "lineWindow")
    }
}
