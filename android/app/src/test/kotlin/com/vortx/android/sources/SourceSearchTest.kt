package com.vortx.android.sources

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File

/**
 * Runs the shared source search vectors (`test/fixtures/source-search-v1.json`) that the Apple and web runners
 * also read, so a search finds the same rows and a sort gives the same order everywhere.
 */
class SourceSearchTest {
    @Test
    fun `query explains alternatives and word prefixes without changing the terms`() {
        assertEquals("", SourceSearchQuery(" --- ").explanation)
        assertEquals("(dv or dovi or dolbyvision) and (4k or 2160 or 2160p) and kes…",
            SourceSearchQuery("Dölby Vision 2160p Kes kes").explanation)
        assertEquals("(hdr10 or hdr10plus)", SourceSearchQuery("HDR10").explanation)
        assertEquals("hdr10plus…", SourceSearchQuery("hdr10+").explanation)
        assertEquals("a… and b… and c… +2", SourceSearchQuery("a b c d e").explanation)
        assertEquals("a".repeat(24) + "…", SourceSearchQuery("a".repeat(200)).explanation)
    }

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
    fun `sort choices include the local provider order`() {
        assertEquals(listOf("addon", "best", "size", "seeders"), SourceSortMode.entries.map { it.key })
        assertEquals(SourceSortMode.BEST, SourceSortMode.fromKey(null))
        assertEquals(SourceSortMode.BEST, SourceSortMode.fromKey("SIZE"))
        assertEquals(SourceSortMode.SEEDERS, SourceSortMode.fromKey("seeders"))
    }

    @Test
    fun explicitBestRanksAdmittedRowsEvenWithAddonPlaybackOrder() {
        val low = StreamSource(id = "low", addon = "Same", title = "Film 720p", url = "https://example.invalid/1")
        val high = low.copy(id = "high", title = "Film 2160p", url = "https://example.invalid/2")
        val tied = high.copy(id = "tie", url = "https://example.invalid/3")
        val providers = listOf(StreamGroup("Same", listOf(low, high, tied), base = "A"))
        val prefs = SourcePrefsSnapshot.DEFAULT.copy(useAddonOrder = true)
        val displayed = SourceSortPolicy.manualBest(providers, prefs, null, com.vortx.android.usenet.UsenetReleaseMemory.Snapshot.EMPTY)
        assertEquals(listOf(high, tied, low), displayed.single().streams)
        assertTrue(displayed.single().streams.first() === high)
        assertTrue(StreamRanking.best(providers, prefs = prefs) === low)
        assertEquals(listOf(low, high, tied), providers.single().streams)
        val filtered = listOf(providers.single().copy(streams = listOf(low, tied)))
        val projected = SourceSortPolicy.bestGroups(filtered, displayed)
        assertEquals(listOf(tied, low), projected.single().streams)
        assertTrue(projected.single().streams.first() === tied)
        val empty = filtered.single().copy(base = "B", streams = emptyList())
        val other = filtered.single().copy(base = "C", streams = listOf(high.copy()))
        val mixed = SourceSortPolicy.bestGroups(listOf(filtered.single(), empty, other), listOf(other) + displayed)
        assertEquals(listOf("C", "A", "B"), mixed.map { it.base })
        assertTrue(mixed[0].streams.single() === other.streams.single())
        assertTrue(mixed.last().streams.isEmpty())
        assertTrue(SourceSortPolicy.manualBest(displayed, prefs.copy(useAddonOrder = false), null,
            com.vortx.android.usenet.UsenetReleaseMemory.Snapshot.EMPTY) === displayed)
    }

    @Test
    fun providerOrderUsesOnlyEligibleRowsAndKeepsRankedPlaybackIntact() {
        val a = StreamSource(id = "repeated", addon = "Same", title = "First", url = "https://example.invalid/1")
        val b = a.copy(title = "Second", url = "https://example.invalid/2")
        val hidden = a.copy(title = "Hidden")
        val fast = StreamGroup("Same", listOf(b.copy()), base = "a", addonSlot = 1)
        val late = StreamGroup("Same", listOf(a, hidden, b), base = "A", addonSlot = 0)
        val ranked = listOf(fast, late.copy(streams = listOf(b, a)))
        val marked = SourceSortPolicy.captureOrder(listOf(fast, late), ranked)
        assertEquals(listOf("a", "A"), marked.map { it.base })
        assertEquals(listOf(b, a), marked.last().streams)
        val display = SourceSortPolicy.addonGroups(marked)
        assertEquals(listOf("A", "a"), display.map { it.base })
        assertEquals(listOf(a, b), display.first().streams)
        assertTrue(display.first().streams.first() === a)
        assertTrue(display.last().streams.single() === fast.streams.single())
        assertEquals(listOf(b, a), ranked.last().streams)
        assertEquals(listOf(fast), SourceSortPolicy.addonGroups(listOf(fast)))
        // A smaller re-authorized projection cannot recover anything from the old permutation.
        val changed = marked.last().copy(streams = listOf(a))
        assertEquals(listOf(a), SourceSortPolicy.addonGroups(listOf(changed)).single().streams)
        assertEquals(listOf("A", "a"), SourceSortPolicy.addonTabs(marked).map { it.base })
        assertEquals(3, SourceSortPolicy.addonTabs(marked).sumOf { it.streams.size })

        val english = a.copy(title = "Title.720p.English.WEB")
        val secondEnglish = b.copy(title = "Title.2160p.English.WEB")
        val japanese = a.copy(title = "Title.1080p.Japanese.WEB")
        val provider = late.copy(streams = listOf(english, japanese, secondEnglish))
        val best = provider.copy(streams = listOf(secondEnglish, japanese, english))
        val auto = SourceSortPolicy.captureOrder(listOf(provider), listOf(best))
        val hinted = SourceSortPolicy.captureOrder(listOf(provider), listOf(best), audioHint = "ja")
        assertEquals(provider.streams, SourceSortPolicy.addonGroups(auto).single().streams)
        assertEquals(listOf(japanese, english, secondEnglish), SourceSortPolicy.addonGroups(hinted).single().streams)
        assertEquals(best.streams, hinted.single().streams)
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
    fun `remember filters respects off and never stores the search`() {
        val store = MemoryStore(enabled = false)
        val memory = memory(store)
        val chips = SourceQuickFilters(SourceCacheFacet.CONFIRMED, SourceRangeFacet.HDR10_PLUS, SourceCodecFacet.AV1, SourceSearchQuery("kestrel"))
        assertFalse(memory.enabled)
        memory.remember(chips)
        assertTrue(store.values.isEmpty())
        assertEquals(SourceQuickFilters(), memory.restored())

        memory.setEnabled(true)
        assertTrue(store.enabled)
        memory.remember(chips)
        assertEquals(chips.pills, memory.restored())
        assertFalse(memory.restored().search.isActive)
        assertFalse(store.values.values.any { it.contains("kestrel") })
    }

    @Test
    fun `remembered chips belong to one profile and reset forgets them`() {
        val store = MemoryStore(enabled = true)
        var profile = "owner"
        val memory = memory(store) { profile }
        memory.remember(SourceQuickFilters(codec = SourceCodecFacet.HEVC))
        profile = "kids"
        assertEquals(SourceQuickFilters(), memory.restored())
        memory.remember(SourceQuickFilters(cache = SourceCacheFacet.UNKNOWN))
        assertEquals("one saved value per profile", setOf(SourceQuickFilterMemory.storageKey("owner"),
            SourceQuickFilterMemory.storageKey("kids")), store.values.keys)
        profile = "owner"
        assertEquals(SourceQuickFilters(codec = SourceCodecFacet.HEVC), memory.restored())
        memory.remember(SourceQuickFilters())
        assertEquals(SourceQuickFilters(), memory.restored())
        assertFalse(SourceQuickFilterMemory.storageKey("owner") in store.values)
        profile = "kids"
        assertEquals(SourceQuickFilters(cache = SourceCacheFacet.UNKNOWN), memory.restored())
    }

    @Test
    fun `turning the setting off forgets every profile`() {
        val store = MemoryStore(enabled = true)
        var profile = "owner"
        val memory = memory(store) { profile }
        memory.remember(SourceQuickFilters(range = SourceRangeFacet.DOLBY_VISION))
        profile = "kids"
        memory.remember(SourceQuickFilters(codec = SourceCodecFacet.AV1))
        store.values["vortx.streams.savedQuickFiltersOther"] = "kept"
        memory.setEnabled(false)
        assertFalse(store.enabled)
        assertEquals(mapOf("vortx.streams.savedQuickFiltersOther" to "kept"), store.values.toMap())
        memory.setEnabled(true)
        assertEquals(SourceQuickFilters(), memory.restored())
    }

    @Test
    fun `unreadable or unknown saved values restore nothing rather than a guess`() {
        val store = MemoryStore(enabled = true)
        val key = SourceQuickFilterMemory.storageKey("owner")
        val memory = memory(store)
        store.values[key] = "{not json"
        assertEquals(SourceQuickFilters(), memory.restored())
        store.values[key] = """{"cache":"SOMETIMES","range":"HDR11","codec":"AV1","owner":"${ownerTag()}"}"""
        assertEquals(SourceQuickFilters(codec = SourceCodecFacet.AV1), memory.restored())
        store.values[key] = "\"HEVC\""
        assertEquals(SourceQuickFilters(), memory.restored())
        // A bad entry never blocks remembering a good one.
        memory.remember(SourceQuickFilters(range = SourceRangeFacet.SDR))
        assertEquals(SourceQuickFilters(range = SourceRangeFacet.SDR), memory.restored())
    }

    @Test
    fun `a malformed entry costs only its own profile`() {
        val store = MemoryStore(enabled = true)
        var profile = "kids"
        val memory = memory(store) { profile }
        memory.remember(SourceQuickFilters(codec = SourceCodecFacet.HEVC))
        store.values[SourceQuickFilterMemory.storageKey("owner")] = """{"cache":["CONFIRMED"],"range":7}"""
        profile = "guest"
        memory.remember(SourceQuickFilters(range = SourceRangeFacet.HDR10))
        profile = "owner"
        assertEquals(SourceQuickFilters(), memory.restored())
        profile = "kids"
        assertEquals(SourceQuickFilters(codec = SourceCodecFacet.HEVC), memory.restored())
        profile = "guest"
        assertEquals(SourceQuickFilters(range = SourceRangeFacet.HDR10), memory.restored())
    }

    @Test
    fun `both keys stay on this device`() {
        assertEquals("vortx.streams.rememberQuickFilters", SourceQuickFilterMemory.ENABLED_KEY)
        assertEquals("vortx.streams.savedQuickFilters.", SourceQuickFilterMemory.KEY_PREFIX)
        assertEquals("vortx.streams.savedQuickFilters.owner", SourceQuickFilterMemory.storageKey("owner"))
        assertFalse(com.vortx.android.backup.SettingsBackup.isSyncable(SourceQuickFilterMemory.ENABLED_KEY))
        assertFalse(com.vortx.android.backup.SettingsBackup.isSyncable(SourceQuickFilterMemory.storageKey("owner")))
        assertFalse(com.vortx.android.backup.SettingsBackup.isSyncable(SourceQuickFilterMemory.storageKey("8f1c6a2e-profile")))
    }

    /** A confirmed device owner: the memory reads and writes nothing without one (SourceQuickFilterMemoryAccountOwnerTest). */
    private fun memory(store: MemoryStore, profile: () -> String = { "owner" }) =
        SourceQuickFilterMemory(store, activeProfileId = profile, owner = { "account-a" })

    private fun ownerTag() = SourceQuickFilterMemory.ownerTag("account-a")

    private class MemoryStore(override var enabled: Boolean = false) : SourceQuickFilterMemory.Store {
        val values = linkedMapOf<String, String>()
        override fun read(key: String): String? = values[key]
        override fun write(key: String, value: String?) { if (value == null) values.remove(key) else values[key] = value }
        override fun keys(): Set<String> = values.keys.toSet()
    }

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
