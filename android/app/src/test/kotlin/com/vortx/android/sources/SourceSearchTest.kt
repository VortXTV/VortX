package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * Runs the shared source search vectors (`test/fixtures/source-search-v1.json`) that the Apple and web runners
 * also read, so a search finds the same rows and a sort gives the same order everywhere.
 */
class SourceSearchTest {
    private data class Row(val id: String, val addon: String, val source: StreamSource)

    @Test
    fun `queries match the shared vectors`() {
        val fixture = fixture()
        val rows = androidRows(fixture)
        val ids = rows.map { it.id }.toSet()
        // One group per row, so the projection is read through the real list index the screens use.
        val groups = rows.map { StreamGroup(it.addon, listOf(it.source), "https://${it.id}.invalid") }
        val index = SourceQuickFilterIndex(groups, ::sourceSearchFacts)
        val documents = rows.map { sourceSearchDocument(it.addon, it.source, sourceSearchFacts(it.source)) }
        val failures = mutableListOf<String>()
        val queries = fixture.getJSONArray("queries")
        for (position in 0 until queries.length()) {
            val vector = queries.getJSONObject(position)
            val text = vector.getString("query")
            val terms = strings(vector.getJSONArray("terms"))
            val want = strings(vector.getJSONArray("expect")).filter { it in ids }
            val query = SourceSearchQuery(text)
            compare(failures, text, "terms", query.terms, terms)
            compare(failures, text, "isActive", query.isActive, terms.isNotEmpty())
            compare(failures, text, "text", query.text, text)
            val projected = index.matchingGroups(SourceQuickFilters(search = query)).flatMap { group -> group.streams.map { it.id } }
            compare(failures, text, "projection", projected, want)
            val direct = rows.filterIndexed { row, _ -> !query.isActive || query.matches(documents[row]) }.map { it.id }
            compare(failures, text, "matches", direct, want)
        }
        report(failures, queries.length())
    }

    @Test
    fun `sorts match the shared vectors`() {
        val fixture = fixture()
        val rows = androidRows(fixture)
        val ids = rows.map { it.id }.toSet()
        val failures = mutableListOf<String>()
        val sorts = fixture.getJSONArray("sorts")
        var count = 0
        for (position in 0 until sorts.length()) {
            val vector = sorts.getJSONObject(position)
            if ("android" !in strings(vector.getJSONArray("platforms"))) continue
            count++
            val key = vector.getString("key")
            val mode = SourceSortMode.fromKey(key)
            compare(failures, key, "mode", mode.key, vector.optString("readsAs", key))
            val sorted = sortedSources(rows.map { it.source }, key).map { it.id }
            compare(failures, key, "order", sorted, strings(vector.getJSONArray("expect")).filter { it in ids })
        }
        assertEquals(4, count)
        report(failures, count)
    }

    @Test
    fun `sort keys and labels are the stored defaultSourceSort ids`() {
        assertEquals(listOf("best", "size", "seeders"), SourceSortMode.entries.map { it.key })
        assertEquals(SourceSortMode.BEST, SourceSortMode.fromKey(null))
        assertEquals(SourceSortMode.BEST, SourceSortMode.fromKey("SIZE"))
        assertEquals(SourceSortMode.SEEDERS, SourceSortMode.fromKey("seeders"))
    }

    @Test
    fun `sort reads each key once, keeps ties in order and leaves Best untouched`() {
        val items = listOf("a" to 2, "b" to 5, "c" to 2, "d" to -1, "e" to 5)
        var reads = 0
        val sorted = SourceSortPolicy.sorted(items, SourceSortMode.SEEDERS, size = { 0.0 }, seeders = { reads++; it.second })
        assertEquals(listOf("b", "e", "a", "c", "d"), sorted.map { it.first })
        assertEquals(items.size, reads)
        assertTrue(SourceSortPolicy.sorted(items, SourceSortMode.BEST, { error("unread") }, { error("unread") }) === items)
        assertTrue(SourceSortPolicy.sorted(emptyList<String>(), SourceSortMode.SIZE, { 1.0 }, { 1 }).isEmpty())
    }

    @Test
    fun `remember filters is off by default and never stores the search`() {
        val store = MemoryStore()
        val memory = SourceQuickFilterMemory(store) { "owner" }
        val chips = SourceQuickFilters(SourceCacheFacet.CONFIRMED, SourceRangeFacet.HDR10_PLUS, SourceCodecFacet.AV1, SourceSearchQuery("kestrel"))
        assertFalse(memory.enabled)
        memory.remember(chips)
        assertNull(store.saved)
        assertEquals(SourceQuickFilters(), memory.restored())

        memory.setEnabled(true)
        assertTrue(store.enabled)
        memory.remember(chips)
        assertEquals(chips.pills, memory.restored())
        assertFalse(memory.restored().search.isActive)
        assertFalse(store.saved.orEmpty().contains("kestrel"))
    }

    @Test
    fun `remembered chips belong to one profile and reset forgets them`() {
        val store = MemoryStore(enabled = true)
        var profile = "owner"
        val memory = SourceQuickFilterMemory(store) { profile }
        memory.remember(SourceQuickFilters(codec = SourceCodecFacet.HEVC))
        profile = "kids"
        assertEquals(SourceQuickFilters(), memory.restored())
        memory.remember(SourceQuickFilters(cache = SourceCacheFacet.UNKNOWN))
        profile = "owner"
        assertEquals(SourceQuickFilters(codec = SourceCodecFacet.HEVC), memory.restored())
        memory.remember(SourceQuickFilters())
        assertEquals(SourceQuickFilters(), memory.restored())
        profile = "kids"
        assertEquals(SourceQuickFilters(cache = SourceCacheFacet.UNKNOWN), memory.restored())
    }

    @Test
    fun `turning the setting off forgets every profile`() {
        val store = MemoryStore(enabled = true)
        val memory = SourceQuickFilterMemory(store) { "owner" }
        memory.remember(SourceQuickFilters(range = SourceRangeFacet.DOLBY_VISION))
        memory.setEnabled(false)
        assertFalse(store.enabled)
        assertNull(store.saved)
        memory.setEnabled(true)
        assertEquals(SourceQuickFilters(), memory.restored())
    }

    @Test
    fun `unreadable or unknown saved values restore nothing rather than a guess`() {
        val store = MemoryStore(enabled = true, saved = "{not json")
        val memory = SourceQuickFilterMemory(store) { "owner" }
        assertEquals(SourceQuickFilters(), memory.restored())
        store.saved = """{"owner":{"cache":"SOMETIMES","range":"HDR11","codec":"AV1"}}"""
        assertEquals(SourceQuickFilters(codec = SourceCodecFacet.AV1), memory.restored())
        store.saved = """{"owner":"HEVC"}"""
        assertEquals(SourceQuickFilters(), memory.restored())
        // A bad entry never blocks remembering a good one.
        memory.remember(SourceQuickFilters(range = SourceRangeFacet.SDR))
        assertEquals(SourceQuickFilters(range = SourceRangeFacet.SDR), memory.restored())
    }

    @Test
    fun `both keys stay on this device`() {
        assertEquals("vortx.streams.rememberQuickFilters", SourceQuickFilterMemory.ENABLED_KEY)
        assertEquals("vortx.streams.savedQuickFilters", SourceQuickFilterMemory.SAVED_KEY)
        val backup = listOf(File("src/main"), File("app/src/main"), File("android/app/src/main"))
            .map { File(it, "kotlin/com/vortx/android/backup/SettingsBackup.kt") }.first(File::isFile).readText()
        val deviceLocal = backup.substringAfter("val DEVICE_LOCAL_KEYS").substringBefore("\n    )")
        assertTrue(deviceLocal.contains("\"vortx.streams.rememberQuickFilters\""))
        assertTrue(deviceLocal.contains("\"vortx.streams.savedQuickFilters\""))
    }

    private class MemoryStore(override var enabled: Boolean = false, override var saved: String? = null) :
        SourceQuickFilterMemory.Store

    /** Maps each row per `conventions.rowMapping` (the source row facts stream mapping); android rows only. */
    private fun androidRows(fixture: JSONObject): List<Row> {
        assertEquals(1, fixture.getInt("schemaVersion"))
        val rows = fixture.getJSONArray("rows")
        return (0 until rows.length()).map(rows::getJSONObject)
            .filter { row -> "android" in strings(row.getJSONArray("platforms")) }
            .map { row ->
                val stream = row.getJSONObject("stream")
                val url = stream.stringOrNull("url")
                val infoHash = stream.stringOrNull("infoHash")
                val nzbUrl = stream.stringOrNull("nzbUrl")
                val vortxProvider = stream.stringOrNull("vortxProvider")
                val source = StreamSource(
                    id = row.getString("id"),
                    addon = row.getString("addon"),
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
                Row(row.getString("id"), row.getString("addon"), source)
            }
    }

    private fun compare(failures: MutableList<String>, id: String, field: String, got: Any?, want: Any?) {
        if (got != want) failures += "FAIL '$id' $field: got $got want $want"
    }

    private fun report(failures: List<String>, total: Int) {
        if (failures.isNotEmpty()) fail("${failures.size} mismatches over $total vectors\n" + failures.joinToString("\n"))
    }

    private fun strings(array: JSONArray): List<String> = (0 until array.length()).map(array::getString)

    private fun JSONObject.stringOrNull(key: String): String? = if (has(key) && !isNull(key)) getString(key) else null

    private fun fixture(): JSONObject = JSONObject(fixtureFile().readText())

    private fun fixtureFile(): File = generateSequence(File(System.getProperty("user.dir"))) { it.parentFile }
        .map { File(it, "test/fixtures/source-search-v1.json") }
        .firstOrNull(File::isFile) ?: error("Shared source search vectors are unavailable")
}
