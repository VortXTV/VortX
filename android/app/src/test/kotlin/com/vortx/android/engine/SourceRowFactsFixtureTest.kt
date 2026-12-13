package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.sourceQuickFilterFacts
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * Runs the shared source row facts corpus (`test/fixtures/source-row-facts-v1.json`) that the Apple and web
 * runners also read, so every platform reads a release name into the same pills, facts and labels.
 */
class SourceRowFactsFixtureTest {
    private val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = viewerLanguages(fixture()))

    @Test
    fun `parser readings match the shared fixture`() {
        val failures = mutableListOf<String>()
        val cases = androidCases()
        for ((id, source, expect, viewerPrefs) in cases) {
            val detail = StreamRanking.sourceDetail(source)
            compare(failures, id, "qualityLabel", StreamRanking.qualityLabel(source), expect.getString("qualityLabel"))
            compare(failures, id, "flavorTags", StreamRanking.flavorTags(source), strings(expect.getJSONArray("flavorTags")))
            val wantDetail = expect.getJSONObject("sourceDetail")
            compare(failures, id, "sourceDetail.tags", detail.first, wantDetail.getString("tags"))
            compare(failures, id, "sourceDetail.size", detail.second, wantDetail.stringOrNull("size"))
            compare(failures, id, "watchLabel", StreamRanking.watchLabel(source), expect.getString("watchLabel"))
            compare(failures, id, "cacheReason", cacheReason(StreamRanking.pickReason(source, viewerPrefs)), expect.stringOrNull("cacheReason"))
            compare(failures, id, "rankingSeeders", StreamRanking.seedersForSort(source), expect.intOrNull("rankingSeeders") ?: -1)
        }
        report(failures, cases.size)
    }

    @Test
    fun `row facts match the shared fixture`() {
        val failures = mutableListOf<String>()
        val cases = androidCases()
        for ((id, source, expect, viewerPrefs) in cases) {
            val facts = StreamRanking.rowFacts(source, viewerPrefs)
            val wantFacts = strings(expect.getJSONArray("facts"))
            compare(failures, id, "quality", facts.quality, expect.stringOrNull("qualityPill"))
            compare(failures, id, "pills", facts.pills, strings(expect.getJSONArray("trailingPills")))
            compare(failures, id, "facts", facts.facts, wantFacts)
            compare(failures, id, "factsLine", facts.factsLine, expect.getString("factsLine"))
            compare(failures, id, "tvTail", facts.tvTail, tvTail(wantFacts, expect))
            compare(failures, id, "showsCached", facts.showsCached, expect.getBoolean("showsCached"))
            compare(failures, id, "languageCodes", facts.languages, strings(expect.getJSONArray("languageCodes")))
            compare(failures, id, "displaySeeders", StreamRanking.displaySeeders(source), expect.intOrNull("displaySeeders"))
        }
        report(failures, cases.size)
    }

    @Test
    fun `display Dolby Vision texts match the shared fixture`() {
        val failures = mutableListOf<String>()
        val texts = fixture().getJSONArray("displayDolbyVision")
        for (index in 0 until texts.length()) {
            val entry = texts.getJSONObject(index)
            val text = entry.getString("text")
            val routingSource = StreamSource(id = "display-dolby-vision-$index", addon = "Fixture", title = text)
            compare(failures, text, "display", StreamRanking.isDolbyVisionDisplay(text), entry.getBoolean("display"))
            compare(failures, text, "routing", StreamRanking.isDolbyVision(routingSource), entry.getBoolean("routing"))
        }
        report(failures, texts.length())
    }

    @Test
    fun `quick filter facets match the shared fixture`() {
        val failures = mutableListOf<String>()
        val cases = androidCases()
        for ((id, source, expect) in cases) {
            val facets = sourceQuickFilterFacts(source)
            val want = expect.getJSONObject("filters").getJSONObject("android")
            compare(failures, id, "ranges", facets.ranges.map { it.name }, strings(want.getJSONArray("ranges")))
            compare(failures, id, "codecs", facets.codecs.map { it.name }, strings(want.getJSONArray("codecs")))
        }
        report(failures, cases.size)
    }

    @Test
    fun `seeder counts read with en-US grouping`() {
        assertEquals("1 seeder", StreamRanking.seedersText(1))
        assertEquals("0 seeders", StreamRanking.seedersText(0))
        assertEquals("212 seeders", StreamRanking.seedersText(212))
        assertEquals("1,402 seeders", StreamRanking.seedersText(1_402))
        assertEquals("1,000,000 seeders", StreamRanking.seedersText(1_000_000))
    }

    @Test
    fun `screen readers hear formats spelled out`() {
        val byId = androidCases().associate { it.id to it.source }
        fun spoken(id: String) = StreamRanking.spokenRowFacts(StreamRanking.rowFacts(requireNotNull(byId[id]), prefs))
        assertEquals(
            "4K, Dolby Vision, HDR10 plus, Dolby Atmos 5.1, WEB, HEVC, 18.4 gigabytes, 212 seeders, English, Spanish",
            spoken("sample-09-harborline-4k-seeds"),
        )
        assertEquals(
            "4K, HDR10, DTS-HD Master Audio 7.1, BluRay, HEVC, 31.9 gigabytes, 87 seeders, Spanish",
            spoken("sample-11-harborline-4k-dts-hd-ma"),
        )
        assertEquals("Cam recording, H.264, 1.4 gigabytes, 320 seeders", spoken("sample-13-harborline-hdcam"))
        assertEquals("1080p, AAC 5.1, WEB, HEVC, Direct, 2.6 gigabytes", spoken("sample-15-home-server-direct"))
    }

    private data class FixtureCase(
        val id: String,
        val source: StreamSource,
        val expect: JSONObject,
        /** The viewer's languages for this case: its own list when given, else the conventions' list. */
        val prefs: SourcePrefsSnapshot,
    )

    private fun viewerLanguages(json: JSONObject): List<String> =
        strings(json.getJSONObject("conventions").getJSONArray("viewerAudioLanguages"))

    /** Maps each case per `conventions.streamMapping.android`; the case id keys the ranker's text cache. */
    private fun androidCases(): List<FixtureCase> {
        val fixture = fixture()
        assertEquals(1, fixture.getInt("schemaVersion"))
        val cases = fixture.getJSONArray("cases")
        return (0 until cases.length()).map(cases::getJSONObject)
            .filter { case -> strings(case.getJSONArray("platforms")).contains("android") }
            .map { case ->
                val stream = case.getJSONObject("stream")
                val url = stream.stringOrNull("url")
                val infoHash = stream.stringOrNull("infoHash")
                val nzbUrl = stream.stringOrNull("nzbUrl")
                val vortxProvider = stream.stringOrNull("vortxProvider")
                val source = StreamSource(
                    id = case.getString("id"),
                    addon = case.getString("addon"),
                    title = stream.stringOrNull("name") ?: "",
                    description = stream.stringOrNull("description"),
                    url = url,
                    infoHash = infoHash,
                    nzbUrl = nzbUrl,
                    filename = stream.optJSONObject("behaviorHints")?.stringOrNull("filename"),
                    vortxProvider = vortxProvider,
                    isTorrent = url == null && infoHash != null && nzbUrl == null,
                    isMediaServer = vortxProvider != null,
                )
                val viewer = case.optJSONArray("viewerAudioLanguages")?.let(::strings) ?: viewerLanguages(fixture)
                FixtureCase(case.getString("id"), source, case.getJSONObject("expect"), prefs.copy(audioLanguages = viewer))
            }
    }

    /** Android TV keeps size and seeders on its meta line, so its badge row tail drops those two pieces. */
    private fun tvTail(facts: List<String>, expect: JSONObject): List<String> {
        val size = expect.getJSONObject("sourceDetail").stringOrNull("size")
        return facts.filter { it != size && !it.endsWith(" seeder") && !it.endsWith(" seeders") }
    }

    /** The cache part of a pick reason: its first piece when that piece says the source is instant. */
    private fun cacheReason(reason: String?): String? =
        reason?.split(" · ")?.firstOrNull()?.takeIf { it.startsWith("instant from") }

    private fun compare(failures: MutableList<String>, id: String, field: String, got: Any?, want: Any?) {
        if (got != want) failures += "FAIL $id $field: got $got want $want"
    }

    private fun report(failures: List<String>, total: Int) {
        if (failures.isNotEmpty()) fail("${failures.size} mismatches over $total entries\n" + failures.joinToString("\n"))
    }

    private fun strings(array: JSONArray): List<String> = (0 until array.length()).map(array::getString)

    private fun JSONObject.stringOrNull(key: String): String? = if (has(key) && !isNull(key)) getString(key) else null

    private fun JSONObject.intOrNull(key: String): Int? = if (has(key) && !isNull(key)) getInt(key) else null

    private fun fixture(): JSONObject = JSONObject(fixtureFile().readText())

    private fun fixtureFile(): File = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
        .map { File(it, "test/fixtures/source-row-facts-v1.json") }
        .firstOrNull(File::isFile) ?: error("Shared source row facts fixture is unavailable")
}
