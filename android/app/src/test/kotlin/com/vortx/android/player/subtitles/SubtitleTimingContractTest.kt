package com.vortx.android.player.subtitles

import java.io.File
import java.math.BigDecimal
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android contract object against the shared contract (scripts/tests/fixtures/subtitle-timing-contract.json):
 * every constant, every frame ratio, every viewer string by id, the length caps and the dash rule.
 */
class SubtitleTimingContractTest {
    private val contract = JSONObject(fixture("subtitle-timing-contract.json").readText())
    private val copy = contract.getJSONObject("copy")

    @Test fun everyNamedConstantHasTheContractValue() {
        val constants = contract.getJSONObject("constants")
        for (name in constants.keyNames()) {
            val expected = constants.getJSONObject(name).get("value")
            val actual = field(name)
            if (expected is Boolean) assertEquals(name, expected, actual)
            else assertEquals("$name: $actual != $expected", 0, BigDecimal(expected.toString()).compareTo(BigDecimal(actual.toString())))
        }
    }

    @Test fun frameRatiosFollowTheContractTableInOrder() {
        val table = contract.getJSONArray("frameRatios")
        assertEquals(table.length(), SubtitleFrameRatio.entries.size)
        SubtitleFrameRatio.entries.forEachIndexed { index, ratio ->
            val row = table.getJSONObject(index)
            assertEquals(row.getString("id"), ratio.id)
            assertEquals(row.getString("id"), row.getString("label"), ratio.label)
            assertEquals(row.getString("id"), row.getLong("numerator"), ratio.numerator)
            assertEquals(row.getString("id"), row.getLong("denominator"), ratio.denominator)
            assertEquals(ratio, SubtitleFrameRatio.fromId(ratio.id))
        }
    }

    @Test fun everyViewerStringMatchesTheContractById() {
        for (id in copy.keyNames()) {
            val entry = copy.getJSONObject(id)
            assertEquals(id, entry.getString("text"), field(id))
            if (entry.has("detail")) assertEquals("$id detail", entry.getString("detail"), field("${id}_DETAIL"))
            else assertFalse("$id has no detail", hasField("${id}_DETAIL"))
        }
    }

    @Test fun filledCopyStaysWithinTheLengthCaps() {
        val fill = contract.getJSONObject("fill")
        val delay = fill.getString("d")
        val label = fill.getString("label")
        // The fill values are what the Android formatter and ratio table produce at their longest.
        assertEquals(delay, SubtitleTimingMath.formatTenths(SubtitleTimingContract.HAND_MAX_ABS_S * 10))
        assertEquals(delay.length, SubtitleTimingMath.formatTenths(-SubtitleTimingContract.HAND_MAX_ABS_S * 10).length)
        assertTrue(SubtitleFrameRatio.entries.any { it.label == label })
        assertEquals(label.length, SubtitleFrameRatio.entries.maxOf { it.label.length })
        val caps = contract.getJSONObject("caps")
        for (id in copy.keyNames()) {
            val role = copy.getJSONObject(id).getString("role")
            val cap = caps.opt(role) ?: continue
            val fields = if (cap is JSONObject) mapOf(id to cap.getString("text"), "${id}_DETAIL" to cap.getString("detail"))
            else mapOf(id to cap as String)
            for ((name, capName) in fields) {
                if (!hasField(name)) continue
                val filled = (field(name) as String).replace("{d}", delay).replace("{label}", label)
                val limit = field(capName) as Int
                assertTrue("$name \"$filled\" is over $capName", filled.codePointCount(0, filled.length) <= limit)
            }
        }
    }

    @Test fun noLongDashAndTheMinusSignOnlyInEarlierStepLabels() {
        val source = contractSource()
        assertFalse("long dash in the contract source", Regex("[\u2012-\u2015]").containsMatchIn(source))
        assertFalse("escaped long dash in the contract source", Regex("""\\u201[2-5]""", RegexOption.IGNORE_CASE).containsMatchIn(source))
        val minusLines = source.lines().filter { '\u2212' in it }.map { it.trim().substringBefore(" =") }
        assertEquals(listOf("const val R_STEP_EARLIER_COARSE", "const val R_STEP_EARLIER_FINE"), minusLines)
        for (id in copy.keyNames()) {
            val text = field(id) as String
            if (copy.getJSONObject(id).getString("role") == "stepLabel") assertFalse("$id uses a hyphen", '-' in text)
        }
    }

    @Test fun copyNeverNamesABuildFlavorEngineOrPlayer() {
        val banned = Regex("""\b(lib)?mpv\b|media3|exoplayer|avplayer|avkit|aether|ksplayer|ffmpeg|engine|flavou?r|sideload|\blite\b|\bfull\b|store build|play build""",
            RegexOption.IGNORE_CASE)
        for (id in copy.keyNames()) {
            listOf(id, "${id}_DETAIL").filter(::hasField).forEach { assertFalse(it, banned.containsMatchIn(field(it) as String)) }
        }
        SubtitleFrameRatio.entries.forEach { assertFalse(it.id, banned.containsMatchIn(it.label)) }
    }

    @Test fun settingGateAndPersistenceKeysMatchTheContract() {
        val setting = contract.getJSONObject("setting")
        assertEquals(setting.getString("nativeKey"), SubtitleTimingContract.SETTING_KEY)
        assertEquals(setting.getBoolean("default"), SubtitleTimingContract.AUTO_TIMING_DEFAULT)
        assertEquals(contract.getJSONObject("remoteGate").getString("name"), SubtitleTimingContract.REMOTE_GATE)
        val persistence = contract.getJSONObject("persistence")
        assertEquals(persistence.getString("nativeKeyPrefix"), SubtitleTimingContract.MEMORY_KEY_PREFIX)
        assertEquals(persistence.getJSONObject("legacyKeys").getString("android"), SubtitleTimingContract.LEGACY_MEMORY_KEY)
        val prefixes = persistence.getJSONObject("subtitleKeyPrefixes")
        assertEquals(prefixes.getString("addon"), SubtitleTimingContract.SUBTITLE_KEY_ADDON)
        assertEquals(prefixes.getString("pool"), SubtitleTimingContract.SUBTITLE_KEY_POOL)
        assertEquals(prefixes.getString("file"), SubtitleTimingContract.SUBTITLE_KEY_FILE)
        assertEquals(prefixes.getString("embedded"), SubtitleTimingContract.SUBTITLE_KEY_EMBEDDED)
        assertEquals(setOf("addon", "pool", "file", "embedded"), prefixes.keyNames())
    }

    private fun field(name: String): Any? = SubtitleTimingContract::class.java.getField(name).get(null)

    private fun hasField(name: String): Boolean = runCatching { SubtitleTimingContract::class.java.getField(name) }.isSuccess

    private fun contractSource(): String {
        val relative = "src/main/kotlin/com/vortx/android/player/subtitles/SubtitleTimingContract.kt"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Could not find actual $relative")
    }

    private companion object {
        /** Android's compile-time JSONObject has no keySet; read the key iterator instead. */
        fun JSONObject.keyNames(): Set<String> = keys().asSequence().toSet()

        fun fixture(name: String): File = generateSequence(File(System.getProperty("user.dir")).absoluteFile) { it.parentFile }
            .map { File(it, "scripts/tests/fixtures/$name") }
            .firstOrNull(File::isFile) ?: error("Shared subtitle timing fixture $name is unavailable")
    }
}
