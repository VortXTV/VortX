package com.vortx.android.player.subtitles

import com.vortx.android.player.subtitles.SubtitleTimingFixtures.optional
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The mount ledger (design 5.7): one player file per (subtitle, base) per load, a reselect that never counts,
 * and a refusal that keeps the active subtitle. Replays the shared mountLedger vectors (every platform's
 * vector, since only the limits differ) and pins the Android libmpv defaults.
 */
class SubtitleMountLedgerTest {
    @Test fun sharedLedgerVectors() {
        val list = SubtitleTimingFixtures.vectors.getJSONArray("mountLedger")
        assertTrue(list.length() > 0)
        for (index in 0 until list.length()) {
            val vector = list.getJSONObject(index)
            replay(vector.getString("id"), vector)
        }
    }

    @Test fun androidDefaultsAreTheLibmpvBounds() {
        val ledger = SubtitleMountLedger()
        assertEquals(SubtitleTimingContract.ANDROID_MPV_RETAINED_FILES, ledger.maxFiles)
        assertEquals(48, ledger.maxFiles)
        assertEquals(32L * 1024 * 1024, ledger.maxBytes)
    }

    @Test fun the49thDistinctMountIsRefusedAndTheActiveSubtitleStays() {
        val ledger = SubtitleMountLedger()
        val bases = listOf(SubtitleMountBase.Original, SubtitleMountBase.EngineCorrected) +
            SubtitleFrameRatio.entries.map(SubtitleMountBase::Ratio)
        var track = 100
        for (subtitle in 0 until 6) for (base in bases) {
            assertEquals(SubtitleMountLedger.Decision.Add, ledger.request("addon:s$subtitle", base, 1_000))
            ledger.record("addon:s$subtitle", base, track++, 1_000)
        }
        assertEquals(48, ledger.count)
        val active = ledger.active
        assertEquals(SubtitleMountLedger.Decision.Full, ledger.request("addon:extra", SubtitleMountBase.Original, 1))
        assertEquals(active, ledger.active)
        // A reselect never counts, even at the limit, and makes that pair active.
        assertEquals(SubtitleMountLedger.Decision.Reselect(100), ledger.request("addon:s0", SubtitleMountBase.Original, 1_000))
        assertEquals(SubtitleMountLedger.MountKey("addon:s0", SubtitleMountBase.Original), ledger.active)
        assertEquals(48, ledger.count)
    }

    @Test fun bytesPastThe32MiBBoundAreRefused() {
        val ledger = SubtitleMountLedger()
        val bound = 32L * 1024 * 1024
        assertEquals(SubtitleMountLedger.Decision.Full, ledger.request("addon:A", SubtitleMountBase.Original, bound + 1))
        assertEquals(SubtitleMountLedger.Decision.Add, ledger.request("addon:A", SubtitleMountBase.Original, bound))
        ledger.record("addon:A", SubtitleMountBase.Original, 7, bound - 10)
        assertEquals(SubtitleMountLedger.Decision.Add, ledger.request("addon:B", SubtitleMountBase.Original, 10))
        assertEquals(SubtitleMountLedger.Decision.Full, ledger.request("addon:B", SubtitleMountBase.Original, 11))
        assertEquals(SubtitleMountLedger.MountKey("addon:A", SubtitleMountBase.Original), ledger.active)
    }

    @Test fun nonsenseSizesAreRefusedWithoutCounting() {
        val ledger = SubtitleMountLedger(maxFiles = 2, maxBytes = 100)
        assertEquals(SubtitleMountLedger.Decision.Full, ledger.request("addon:A", SubtitleMountBase.Original, -1))
        assertEquals(SubtitleMountLedger.Decision.Full, ledger.request("addon:A", SubtitleMountBase.Original, Long.MAX_VALUE))
        assertEquals(0, ledger.count)
        assertEquals(null, ledger.active)
    }

    @Test fun everyRecordedTrackIsAVariantAndOthersAreNot() {
        val ledger = SubtitleMountLedger()
        ledger.record("addon:A", SubtitleMountBase.Original, 3, 10)
        ledger.record("addon:A", SubtitleMountBase.Ratio(SubtitleFrameRatio.R25_24), 4, 10)
        assertTrue(ledger.isVariant(3))
        assertTrue(ledger.isVariant(4))
        assertFalse(ledger.isVariant(1))
        assertEquals(SubtitleMountLedger.Decision.Reselect(4),
            ledger.request("addon:A", SubtitleMountBase.Ratio(SubtitleFrameRatio.R25_24), 10))
    }

    @Test fun baseIdsRoundTrip() {
        val ids = listOf("original", "engineCorrected") + SubtitleFrameRatio.entries.map { "ratio:${it.id}" }
        ids.forEach { assertEquals(it, SubtitleMountBase.fromId(it)?.id) }
        assertEquals(SubtitleTimingContract.MOUNT_BASES_PER_SUBTITLE, ids.size)
        listOf("ratio:r30_25", "ratio:", "raw", "").forEach { assertEquals(null, SubtitleMountBase.fromId(it)) }
    }

    private fun replay(id: String, vector: JSONObject) {
        val ledger = SubtitleMountLedger(vector.getInt("maxFiles"), vector.getLong("maxBytes"))
        val ops = vector.getJSONArray("ops")
        for (index in 0 until ops.length()) {
            val op = ops.getJSONObject(index)
            val where = "$id op $index"
            when (op.getString("op")) {
                "request" -> assertEquals(where, decision(op.getJSONObject("expect")),
                    ledger.request(op.getString("subtitleKey"), base(op), op.getLong("bytes")))
                "record" -> ledger.record(op.getString("subtitleKey"), base(op), op.getInt("trackId"), op.getLong("bytes"))
                "active" -> {
                    val expect = op.getJSONObject("expect")
                    val expected = SubtitleMountLedger.MountKey(expect.getString("subtitleKey"), base(expect))
                    assertEquals(where, expected, ledger.active)
                }
                "isVariant" -> assertEquals(where, op.getBoolean("expect"), ledger.isVariant(op.getInt("trackId")))
                else -> error("$where: unknown op ${op.getString("op")}")
            }
        }
    }

    private fun base(row: JSONObject): SubtitleMountBase =
        SubtitleMountBase.fromId(row.getString("base")) ?: error("Unknown base ${row.getString("base")}")

    private fun decision(expect: JSONObject): SubtitleMountLedger.Decision = when (expect.getString("decision")) {
        "add" -> SubtitleMountLedger.Decision.Add
        "full" -> SubtitleMountLedger.Decision.Full
        "reselect" -> SubtitleMountLedger.Decision.Reselect(expect.getInt("trackId"))
        else -> error("Unknown decision ${expect.optional("decision")}")
    }
}
