package com.vortx.android.player.subtitles

import com.vortx.android.player.SubtitleTimingVerdict
import java.util.Locale
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/**
 * The adapter returns one typed outcome (design 5.5) instead of one null for every failure: only a decodable
 * rejection is evidence that a subtitle does not fit, and an engine that never answered is never read as one.
 */
class SubtitleReferenceQueryTest {
    private val job = "7C7456B1-7B5A-45C9-8630-66CF5D708E20"
    private val external = "1\n00:00:01,000 --> 00:00:02,000\nOriginal\n\n".toByteArray(Charsets.UTF_8)
    private val reference = timings(8)
    private val engineUnavailable = ReferenceOutcome.EngineUnavailable
    private val invalidInput = ReferenceOutcome.InvalidInput

    private fun timings(count: Int) = List(count) { SubtitleReferenceQuery.Timing(it * 10_000L, it * 10_000L + 2000) }

    private fun cue(start: Long = 1250, end: Long = 2250, text: String = "Native text") =
        JSONObject().put("startMs", start).put("endMs", end).put("text", text)

    private fun reply(cues: JSONArray = JSONArray().put(cue())): JSONObject = JSONObject().put("kind", "subtitle_reference")
        .put("result", JSONObject().put("version", 1).put("status", "aligned").put("originalJob", job)
            .put("coveragePolicy", "verified_windows_v1").put("correctedCueCount", cues.length())
            .put("correction", JSONObject().put("offsetMs", 250).put("driftPpm", 200).put("confidence", 800).put("matched", 8).put("total", 10))
            .put("medianResidualMs", 150).put("workUsed", 40_000_000).put("cues", cues))

    /** The recorded reply of the shipped engine for a mismatched pair (task A0): no job echo, no correction. */
    private fun rejection(reason: String = "low_confidence") =
        "{\"kind\":\"subtitle_reference\",\"result\":{\"reason\":\"$reason\",\"status\":\"rejected\",\"version\":1}}"

    private fun align(reply: JSONObject = reply()) = SubtitleReferenceQuery.align(external, reference, job) { reply.toString() }
    private fun alignRaw(raw: String, rows: List<SubtitleReferenceQuery.Timing> = reference) =
        SubtitleReferenceQuery.align(external, rows, job) { raw }
    private fun aligned(outcome: ReferenceOutcome): SubtitleReferenceQuery.Aligned {
        assertTrue("Expected aligned, got $outcome", outcome is ReferenceOutcome.Aligned)
        return (outcome as ReferenceOutcome.Aligned).aligned
    }
    private fun rejected(cues: Int = reference.size) = ReferenceOutcome.Rejected(SubtitleReferenceFacts(cues))
    private fun result(reply: JSONObject) = reply.getJSONObject("result")
    private fun correction(reply: JSONObject) = result(reply).getJSONObject("correction")

    @Test fun requestUsesTheAdditiveKindAndStringPayloadWithTheCompleteExternalAndReference() {
        val complete = ("1\n00:00:01,000 --> 00:00:02,000\n第一\n\n" +
            "2\n00:30:00,000 --> 00:30:01,000\nBeyond scoring window\n\n").toByteArray(Charsets.UTF_8)
        val duplicates = reference.toMutableList().also { it[1] = it[0] }
        var calls = 0
        aligned(SubtitleReferenceQuery.align(complete, duplicates, job) { request ->
            calls++
            val outer = JSONObject(request)
            assertEquals("subtitle_reference", outer.get("kind"))
            assertTrue(outer.get("payload") is String)
            val body = JSONObject(outer.getString("payload"))
            assertEquals(1, body.getInt("version"))
            assertEquals("verified_windows_v1", body.getString("coveragePolicy"))
            assertEquals(job, body.getString("originalJob"))
            assertEquals("srt", body.getJSONObject("external").getString("kind"))
            assertEquals(String(complete, Charsets.UTF_8), body.getJSONObject("external").getString("text"))
            assertEquals(0L, body.getLong("windowStartMs"))
            assertEquals(900_000L, body.getLong("windowEndMs"))
            assertTrue(body.getBoolean("allowDrift"))
            val rows = body.getJSONArray("referenceCues")
            assertEquals(duplicates.size, rows.length())
            duplicates.forEachIndexed { index, timing ->
                assertEquals(timing.startMs, rows.getJSONObject(index).getLong("startMs"))
                assertEquals(timing.endMs, rows.getJSONObject(index).getLong("endMs"))
            }
            reply().toString()
        })
        assertEquals(1, calls)
    }

    @Test fun aCorrectionIsAlignedAndCarriesTheReferenceFactsWithoutSendingThem() {
        val outcome = SubtitleReferenceQuery.align(external, timings(40), job, referenceLanguage = "jpn", referenceForced = false) { request ->
            val body = JSONObject(JSONObject(request).getString("payload"))
            assertFalse(body.toString().contains("jpn"))
            assertFalse(body.has("language") || body.has("forced"))
            reply().toString()
        }
        assertEquals(SubtitleReferenceFacts(40, "jpn", false), (outcome as ReferenceOutcome.Aligned).facts)
        assertEquals(250L, outcome.aligned.offsetMs)
        assertEquals(SubtitleReferenceFacts(8, null, null), (align() as ReferenceOutcome.Aligned).facts)
    }

    @Test fun aLegacyOrDifferentProjectionCannotReplaceTheOriginalFile() {
        assertEquals(engineUnavailable, align(reply().also { result(it).remove("coveragePolicy") }))
        assertEquals(engineUnavailable, align(reply().also { result(it).put("coveragePolicy", "whole_file") }))
        assertEquals(engineUnavailable, align(reply().also { result(it).remove("correctedCueCount") }))
        for (count in listOf(0, -1, 2, 1.5, "1")) {
            assertEquals(engineUnavailable, align(reply().also { result(it).put("correctedCueCount", count) }))
        }
    }

    @Test fun theUntouchedTailCannotDiluteAnOpeningShiftOrCreateDrift() {
        val starts = List(24) { 10_000L + it * 4_000L } + List(30) { 3_600_000L + it * 4_000L }
        val sent = starts.map { TimedCue(it, it + 1_200, "Cue") }
        val srt = checkNotNull(SubtitleTimingMath.srt(sent))
        for (shift in listOf(8_000L, -8_000L, 5_000L, 25L, 0L)) {
            val rows = JSONArray()
            starts.forEachIndexed { index, start ->
                val moved = start + if (index < 24) shift else 0L
                rows.put(cue(moved, moved + 1_200, "Cue"))
            }
            // Leave the engine's offset and drift unrelated to the measured shift.
            val raw = reply(rows).also { result(it).put("correctedCueCount", 24) }.toString()
            val outcome = SubtitleReferenceQuery.align(srt, timings(24), job) { raw }
            val verdict = SubtitleTimingVerdict.of(outcome, sent) as SubtitleTimingVerdict.Corrected
            assertEquals(shift, verdict.summary.shiftMs)
            assertEquals(0, verdict.summary.ratePpm)
            assertFalse(verdict.summary.foldable)
            val machine = SubtitleTimingMachine(context = SubtitleTimingContext(true, true, true, true))
            machine.apply(SubtitleTimingEvent.Mount("addon:A", SubtitleKind.ADDON, eligible = true, record = null))
            val effects = machine.apply(SubtitleTimingEvent.Verdict(checkNotNull(machine.liveAttempt), verdict.result))
            if (kotlin.math.abs(shift) > 5_000) {
                assertEquals(SubtitleTimingState.Original(SubtitleTimingOriginalReason.NO_REFERENCE), machine.state)
                assertEquals(listOf(SubtitleTimingEffect.Reselect("addon:A", SubtitleMountBase.Original)), effects)
            } else {
                assertEquals(SubtitleTimingState.Corrected(SubtitleTimingSource.REFERENCE, shift, false), machine.state)
            }
        }
    }

    @Test fun anEngineThatNeverAnsweredIsUnavailableNeverARejection() {
        assertEquals(engineUnavailable, alignRaw("{\"kind\":\"error\",\"error\":\"unknown kind\"}"))
        assertEquals(engineUnavailable, SubtitleReferenceQuery.align(external, reference, job) { error("unavailable") })
        assertEquals(engineUnavailable, SubtitleReferenceQuery.align(external, reference, job) { throw UnsatisfiedLinkError("unsupported") })
        assertEquals(engineUnavailable, SubtitleReferenceQuery.align(external, reference, job) { throw NoSuchMethodError("older ABI") })
        listOf("kind", "version", "status", "originalJob").forEach { field ->
            val changed = reply()
            if (field == "kind") changed.put(field, "legacy")
            else result(changed).put(field, when (field) { "version" -> 2; "status" -> "low_confidence"; else -> "foreign-job" })
            assertEquals("Reject $field", engineUnavailable, align(changed))
        }
        assertEquals(engineUnavailable, align(reply().also { result(it).remove("originalJob") }))
        assertEquals(engineUnavailable, align(reply().also { it.remove("result") }))
    }

    @Test fun theRecordedRejectionShapeIsARejectionCarryingTheReferenceSize() {
        assertEquals(rejected(40), alignRaw(rejection(), timings(40)))
        assertEquals(rejected(20), alignRaw(rejection(), timings(20)))
        val facts = SubtitleReferenceFacts(48, "eng", true)
        assertEquals(ReferenceOutcome.Rejected(facts), SubtitleReferenceQuery.align(external, timings(48), job,
            referenceLanguage = "eng", referenceForced = true) { rejection() })
        // A job echo, when the engine sends one, must still be this query's.
        val echoed = "{\"kind\":\"subtitle_reference\",\"result\":{\"originalJob\":\"$job\",\"reason\":\"low_confidence\"," +
            "\"status\":\"rejected\",\"version\":1}}"
        assertEquals(rejected(40), alignRaw(echoed, timings(40)))
        assertEquals(engineUnavailable, alignRaw(echoed.replace(job, "A6E2E0C8-4A12-4F59-9E35-1F4A6C3F1D2B"), timings(40)))
        assertEquals(engineUnavailable, alignRaw(echoed.replace("\"version\":1", "\"version\":2"), timings(40)))
    }

    @Test fun onlyAConfidentMismatchRejectsWhileInputRefusalsAndUndecidedRepliesDoNot() {
        for (reason in listOf("payload_limit", "invalid_payload", "external_file_limit", "unsupported_or_repaired_file",
            "invalid_external_cues", "too_many_cues", "invalid_retimed_cues", "invalid_options", "invalid_cues", "time_range")) {
            assertEquals(reason, invalidInput, alignRaw(rejection(reason), timings(40)))
        }
        for (reason in listOf("insufficient_evidence", "ambiguous", "work_limit", "arithmetic", "a_future_reason")) {
            assertEquals(reason, engineUnavailable, alignRaw(rejection(reason), timings(40)))
        }
        val noReason = "{\"kind\":\"subtitle_reference\",\"result\":{\"status\":\"rejected\",\"version\":1}}"
        assertEquals(engineUnavailable, alignRaw(noReason, timings(40)))
        assertEquals(engineUnavailable, alignRaw(noReason.replace("{\"status\"", "{\"reason\":7,\"status\""), timings(40)))
        assertEquals(engineUnavailable, alignRaw(rejection().replace("\"rejected\"", "\"pending\""), timings(40)))
    }

    @Test fun nonUtf8AndEveryOtherRefusedInputIsInvalidAndNeverCallsResolve() {
        var calls = 0
        val resolve: (String) -> String = { calls++; reply().toString() }
        for (bytes in listOf(byteArrayOf(), ByteArray(1024 * 1024 + 1) { 65 }, byteArrayOf(0xc3.toByte(), 0x28),
            byteArrayOf(0xc0.toByte(), 0x80.toByte()), byteArrayOf(65, 0, 66), "caf\u00e9".toByteArray(Charsets.ISO_8859_1))) {
            assertEquals(invalidInput, SubtitleReferenceQuery.align(bytes, reference, job, resolve = resolve))
        }
        for (rows in listOf(reference.take(7), List(1025) { reference[0] }, reference.reversed(),
            reference.toMutableList().also { it[0] = SubtitleReferenceQuery.Timing(-1, 10) },
            reference.toMutableList().also { it[0] = SubtitleReferenceQuery.Timing(1, 1) },
            reference.toMutableList().also { it[7] = SubtitleReferenceQuery.Timing(1_000_000, 1_080_001) })) {
            assertEquals(invalidInput, SubtitleReferenceQuery.align(external, rows, job, resolve = resolve))
        }
        assertEquals(invalidInput, SubtitleReferenceQuery.align(external, reference, "not-a-job", resolve = resolve))
        assertEquals(invalidInput, SubtitleReferenceQuery.align(external, reference, "zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz", resolve = resolve))
        assertEquals(0, calls)
    }

    @Test fun equalStartDialogueLongCuesAndEveryFullOutputCueSurviveWithoutReparse() {
        val rows = JSONArray()
        rows.put(cue(1250, 25_000, "<i>First</i>\n{\\an8}第二"))
        rows.put(cue(1250, 3000, "Second same-start cue"))
        rows.put(cue(1_800_000, 1_801_000, "Outside estimation window"))
        val aligned = aligned(align(reply(rows)))
        assertEquals(listOf(1250L, 1250L, 1_800_000L), aligned.cues.map { it.startMs })
        assertEquals(listOf("<i>First</i>\n{\\an8}第二", "Second same-start cue", "Outside estimation window"), aligned.cues.map { it.text })
        assertEquals("1\n00:00:01,250 --> 00:00:25,000\n<i>First</i>\n{\\an8}第二\n\n" +
            "2\n00:00:01,250 --> 00:00:03,000\nSecond same-start cue\n\n" +
            "3\n00:30:00,000 --> 00:30:01,000\nOutside estimation window\n\n", String(aligned.srt, Charsets.UTF_8))
        assertEquals(250L, aligned.offsetMs)
        assertEquals(200, aligned.driftPpm)
        assertEquals(800, aligned.confidence)
        val renderer = JSONObject(requireNotNull(SubtitleReferenceQuery.payload(aligned, "日本語")))
        assertEquals(1, renderer.getInt("version"))
        assertEquals("日本語", renderer.getString("language"))
        assertEquals(rows.toString(), renderer.getJSONArray("cues").toString())
        val bytes = aligned.srt
        bytes[0] = 0
        assertEquals('1', String(aligned.srt, Charsets.UTF_8)[0])
    }

    @Test fun anAlignedReplyFailingAnyBoundIsARejectionAndTheBoundsHold() {
        val invalid = mapOf("offsetMs" to listOf(-120_001L, 120_001L), "driftPpm" to listOf(-50_001L, 50_001L),
            "confidence" to listOf(-1L, 699L, 801L, 1001L), "matched" to listOf(7L, 11L, Long.MAX_VALUE), "total" to listOf(7L, 1025L))
        invalid.forEach { (field, values) -> values.forEach { value ->
            assertEquals("$field=$value", rejected(), align(reply().also { correction(it).put(field, value) }))
        } }
        listOf(-1L, 151L).forEach { assertEquals(rejected(), align(reply().also { row -> result(row).put("medianResidualMs", it) })) }
        listOf(0L, 40_000_001L).forEach { assertEquals(rejected(), align(reply().also { row -> result(row).put("workUsed", it) })) }
        assertEquals(rejected(), align(reply(JSONArray())))
        assertEquals(rejected(), align(reply(JSONArray(List(12_001) { cue() }))))
        listOf(-120_000L, 120_000L).forEach { aligned(align(reply().also { row -> correction(row).put("offsetMs", it) })) }
        listOf(-50_000L, 50_000L).forEach { aligned(align(reply().also { row -> correction(row).put("driftPpm", it) })) }
        aligned(align(reply().also { correction(it).put("matched", 8).put("total", 8).put("confidence", 1000) }))
        aligned(align(reply().also { correction(it).put("matched", 700).put("total", 1000).put("confidence", 700) }))
    }

    @Test fun overflowFractionalAndStringNumbersMalformedJsonAndBrokenUnicodeAreUnreadableReplies() {
        val good = reply().toString()
        for (token in listOf("9223372036854775808", "18446744073709551615", "1e100", "250.5", "250.0000000000000000001",
            "1e-1000", "\"250\"", "null", "true")) {
            val raw = good.replace("\"offsetMs\":250", "\"offsetMs\":$token")
            assertNotEquals(good, raw)
            assertEquals("offsetMs=$token", engineUnavailable, alignRaw(raw))
        }
        val badRows = listOf(good + "{}", good.dropLast(1), good.replace("\"kind\":", "'kind':"),
            good.replace("\"Native text\"", "\"\\uD800\""), good.replace("\"Native text\"", "\"bad\ntext\""),
            good.replace("\"Native text\"", "\"bad\uD800text\""), good.replace("\"kind\":", "kind="), "", "[]", "null")
        badRows.forEach { raw -> assertEquals(raw.take(40), engineUnavailable, alignRaw(raw)) }
        assertEquals(engineUnavailable, align(reply().also { result(it).remove("correction") }))
        assertEquals(engineUnavailable, align(reply().also { result(it).remove("cues") }))
    }

    @Test fun aReturnedCueListTheAppCannotWriteBackIsABrokenReplyNotEvidence() {
        val badCues = listOf(cue(-1, 1000), cue(1000, 1000), cue(1001, 1000), cue(0, 91_000_001),
            cue(text = ""), cue(text = "a\u0000b"), cue(text = "é".repeat(8193)))
        badCues.forEach { assertEquals(it.toString(), engineUnavailable, align(reply(JSONArray().put(it)))) }
        assertEquals(engineUnavailable, align(reply(JSONArray().put(cue()).put("not a cue"))))
        val reversed = JSONArray().put(cue(2000, 3000)).put(cue(1000, 1500))
        assertEquals(engineUnavailable, align(reply(reversed)))
        val maximum = JSONArray().put(cue(0, 91_000_000, "é".repeat(8192)))
        aligned(align(reply(maximum)))
        val lastInvalid = JSONArray(List(100) { cue(it * 1000L, it * 1000L + 500) }).put(cue(1, 2))
        assertEquals(engineUnavailable, align(reply(lastInvalid)))
    }

    @Test fun serializedSrtAndRawReplyLimitsMakeTheReplyUnusable() {
        // Raw response remains below 16 MiB, while numbered SRT exceeds its independent 8 MiB cap.
        val rows = JSONArray(List(520) { cue(it * 1000L, it * 1000L + 500, "x".repeat(16_384)) })
        assertEquals(engineUnavailable, align(reply(rows)))
        val oversized = " ".repeat(16 * 1024 * 1024) + reply().toString()
        assertEquals(engineUnavailable, alignRaw(oversized))
        val full = JSONArray(List(12_000) { cue(it * 1000L, it * 1000L + 500, "cue $it") })
        val aligned = aligned(align(reply(full)))
        assertEquals(12_000, aligned.cues.size)
        assertTrue(String(aligned.srt, Charsets.UTF_8).endsWith("cue 11999\n\n"))
    }

    @Test fun rendererHasIndependentUtf8LanguageAndNineMiBLimitsAndIsLocaleIndependent() {
        val aligned = aligned(align())
        assertNotNull(SubtitleReferenceQuery.payload(aligned, "a".repeat(255)))
        assertNull(SubtitleReferenceQuery.payload(aligned, "a".repeat(256)))
        assertNull(SubtitleReferenceQuery.payload(aligned, "é".repeat(128)))
        assertNull(SubtitleReferenceQuery.payload(aligned, "a\u0000b"))
        assertNull(SubtitleReferenceQuery.payload(aligned, "\uD800"))
        val escaped = JSONArray(List(100) { cue(it * 1000L, it * 1000L + 500, "\u0001".repeat(16_384)) })
        val largeRenderer = aligned(align(reply(escaped)))
        assertNull(SubtitleReferenceQuery.payload(largeRenderer, "en"))
        val previous = Locale.getDefault()
        try {
            Locale.setDefault(Locale.forLanguageTag("ar-EG"))
            assertEquals(String(aligned.srt, Charsets.UTF_8), String(aligned(align()).srt, Charsets.UTF_8))
        } finally { Locale.setDefault(previous) }
    }
}
