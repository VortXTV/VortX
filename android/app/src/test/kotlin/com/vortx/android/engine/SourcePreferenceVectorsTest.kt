package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.sources.SourcePrefsSnapshot
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * Runs the shared source list words and audio language vectors (`test/fixtures/source-preferences-v1.json`) that
 * the Apple and web runners also read, so every platform keeps, hides and orders the same sources for the same
 * Hide, Require and Prefer words, the same audio language and the same resolution limits.
 */
class SourcePreferenceVectorsTest {
    @Test
    fun `the words and the audio language keep and order every shared case`() {
        val fixture = JSONObject(fixtureFile().readText())
        assertEquals(1, fixture.getInt("schemaVersion"))
        val cases = fixture.getJSONArray("cases").let { all -> (0 until all.length()).map(all::getJSONObject) }
            .filter { strings(it.getJSONArray("platforms")).contains("android") }
        val failures = mutableListOf<String>()
        for (case in cases) {
            val id = case.getString("id")
            val prefs = snapshot(case.getJSONObject("settings"))
            val entries = case.getJSONArray("streams").let { all -> (0 until all.length()).map(all::getJSONObject) }
            val sources = entries.map { source(id, it) }
            val expect = case.getJSONObject("expect")
            val kept = sources.filter { StreamRanking.passesUserFilters(it.second, prefs) }
            val keptIds = kept.map { it.first }
            val wantKept = strings(expect.getJSONArray("kept"))
            if (keptIds != wantKept) failures += "FAIL $id kept: got $keptIds want $wantKept"
            expect.optJSONArray("order")?.let { want ->
                // Best first; equal scores keep the given order, as the ranker's stable sort does.
                val order = kept.withIndex()
                    .sortedWith(compareByDescending<IndexedValue<Pair<String, StreamSource>>> {
                        StreamRanking.score(it.value.second, prefs)
                    }.thenBy { it.index })
                    .map { it.value.first }
                if (order != strings(want)) failures += "FAIL $id order: got $order want ${strings(want)}"
            }
        }
        if (failures.isNotEmpty()) {
            fail("${failures.size} mismatches over ${cases.size} cases\n" + failures.joinToString("\n"))
        }
    }

    /** The ranking snapshot the case's settings give; every setting the case leaves out is off. */
    private fun snapshot(settings: JSONObject): SourcePrefsSnapshot {
        val regex = settings.optBoolean("keywordsAreRegex", false)
        val exclude = settings.optString("excludeKeywords", "")
        val include = settings.optString("includeKeywords", "")
        return SourcePrefsSnapshot.DEFAULT.copy(
            keywordsAreRegex = regex,
            excludeRegex = SourcePreferencesStore.compilePattern(exclude, regex),
            includeRegex = SourcePreferencesStore.compilePattern(include, regex),
            excludeTerms = terms(exclude),
            includeTerms = terms(include),
            preferTerms = terms(settings.optString("preferKeywords", "")),
            preferredAudioOnly = settings.optBoolean("preferredAudioOnly", false),
            maxResolution = settings.optInt("maxResolution", 0),
            minResolution = settings.optInt("minResolution", 0),
            hideUnknownResolution = settings.optBoolean("hideUnknownResolution", false),
            audioLanguages = settings.optJSONArray("audioLanguages")?.let(::strings) ?: emptyList(),
        )
    }

    /** The store's comma list reading (SourcePreferencesStore.terms): trimmed, lower case, blanks dropped. */
    private fun terms(csv: String): List<String> = csv.split(",").map { it.trim().lowercase() }.filter { it.isNotEmpty() }

    /** Maps one stream per `conventions.streamMapping.android`; the id keys the ranker's text and score caches. */
    private fun source(caseId: String, entry: JSONObject): Pair<String, StreamSource> {
        val stream = entry.getJSONObject("stream")
        val url = stream.stringOrNull("url")
        val infoHash = stream.stringOrNull("infoHash")
        return entry.getString("id") to StreamSource(
            id = caseId + "/" + entry.getString("id"),
            addon = "Fixture",
            title = stream.stringOrNull("name") ?: "",
            description = stream.stringOrNull("description"),
            url = url,
            infoHash = infoHash,
            isTorrent = url == null && infoHash != null,
        )
    }

    private fun strings(array: JSONArray): List<String> = (0 until array.length()).map(array::getString)

    private fun JSONObject.stringOrNull(key: String): String? = if (has(key) && !isNull(key)) getString(key) else null

    private fun fixtureFile(): File = generateSequence(File(System.getProperty("user.dir") ?: ".")) { it.parentFile }
        .map { File(it, "test/fixtures/source-preferences-v1.json") }
        .firstOrNull(File::isFile) ?: error("Shared source preference vectors are unavailable")
}
