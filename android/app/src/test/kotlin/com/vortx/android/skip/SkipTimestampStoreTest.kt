package com.vortx.android.skip

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SkipTimestampStoreTest {
    @get:Rule val directory = TemporaryFolder()

    @Test fun tenThousandRowsMigrateOnceAndOnlyOnePageChangesPerEdit() = runBlocking {
        val file = directory.newFile("skip-timestamps.json")
        val parts = file.resolveSibling(file.name + ".parts")
        val pending = file.resolveSibling(file.name + ".pending")
        val now = System.currentTimeMillis()
        fun key(index: Int) = "skipdb:v3:tt" + (1_000_000 + index) + ":1:1:100:100000"
        val scene = StoredSpan("post_credit", 88_521, null, 0.6, releaseMatched = true)
        val hit = SkipTimestampStore.Entry(now, listOf(scene), 13_000)
        val row = JSONObject("""{"fetchedAt":$now,"storyAware":true,"introEstimateMs":13000,"spans":[
            {"kind":"post_credit","startMs":88521,"endMs":null,"confidence":0.6,"releaseMatched":true}]}""")
        val seed = JSONObject()
        repeat(10_000) { seed.put(key(it), row) }
        seed.put(key(1), JSONObject("""{"fetchedAt":$now,"spans":[]}"""))
        seed.put(key(2), JSONObject("""{"fetchedAt":$now,"spans":[],"storyAware":true}"""))
        file.writeText(seed.toString())
        val legacy = file.length()
        // Simulate interruption before a complete directory can be published.
        pending.mkdir()
        pending.resolve("0.json").writeText("{}")
        val first = SkipTimestampStore(file)
        assertEquals(hit, first.entry(key(0)))
        fun pages() = if (file.exists()) listOf(file) else requireNotNull(parts.listFiles()).toList()
        val files = pages()
        val baseline = 1_000_000_000_000L
        fun mark() = files.forEach { check(it.setLastModified(baseline)) }
        fun measured(name: String) {
            val changed = pages().filter { it.lastModified() != baseline }
            val bytes = changed.sumOf { it.length() }
            println("Android skip cache $name 10000 rows, " + changed.size + " files, $bytes bytes, legacy $legacy")
            assertEquals(1, changed.size)
            assertTrue("only a small page should be replaced", bytes in 1L until legacy / 16)
        }
        assertEquals(10_000, files.sumOf { JSONObject(it.readText()).length() })
        assertTrue(files.size <= 64)
        mark()
        val replacement = hit.copy(introEstimateMs = 99_999)
        first.store(replacement, key(8_125))
        measured("update")
        val second = SkipTimestampStore(file)
        assertEquals(replacement, second.entry(key(8_125)))
        assertEquals(SkipTimestampStore.Entry(now, emptyList(), storyAware = false), second.entry(key(1)))
        assertEquals(SkipTimestampStore.Entry(now, emptyList()), second.entry(key(2)))
        mark()
        val revision = second.revision(key(8_125))
        second.invalidate(key(8_125))
        assertFalse(second.store(hit, key(8_125), revision))
        measured("invalidation")
        second.store(SkipTimestampStore.Entry(now - 86_400_001L, emptyList()), key(3))
        second.store(hit.copy(fetchedAt = now - 14L * 86_400_000L - 1L), key(4))
        val third = SkipTimestampStore(file)
        for (index in listOf(3, 4, 8_125)) assertNull(third.entry(key(index)))
        assertEquals(hit, third.entry(key(9_999)))
        assertTrue(parts.deleteRecursively())
        third.store(replacement, key(10_000))
        assertEquals(replacement, SkipTimestampStore(file).entry(key(10_000)))
    }

    @Test fun estimatesExpireWithTheirEntriesEvenWithoutAProcessRestart() = runBlocking {
        val file = directory.newFile()
        val store = SkipTimestampStore(file)
        val now = System.currentTimeMillis()
        val day = 86_400_000L
        val hit = listOf(StoredSpan("intro", 1000, 11000, 0.35))
        val entries = listOf(
            SkipTimestampStore.Entry(now - 13 * day, hit, 10000) to 10000,
            SkipTimestampStore.Entry(now - 14 * day, hit, 11000) to null,
            SkipTimestampStore.Entry(now, emptyList(), 12000) to 12000,
            SkipTimestampStore.Entry(now - day, emptyList(), 13000) to null,
            SkipTimestampStore.Entry(now + day, hit, 14000) to null,
            SkipTimestampStore.Entry(Long.MIN_VALUE, emptyList(), 15000) to null,
        )
        for ((index, pair) in entries.withIndex()) {
            val key = "skipdb:v2:tt1234567:1:2:${3600 + index}"
            val (entry, expected) = pair
            store.store(entry, key)
            assertEquals(expected, store.entry(key)?.introEstimateMs)
            assertEquals(expected, store.introEstimate(key))
            assertEquals(expected, SkipTimestampStore(file).introEstimate(key))
        }
    }

    @Test fun preSceneEntriesCannotBePromotedByAnUnrelatedWrite() = runBlocking {
        val file = directory.newFile()
        val now = System.currentTimeMillis()
        val key = "skipdb:v3:tt1234567:1:2:102:102000"
        file.writeText("""{"$key":{"fetchedAt":$now,"spans":[]}}""")
        val store = SkipTimestampStore(file)
        store.store(SkipTimestampStore.Entry.miss(), "other")
        val disk = JSONObject(file.readText())
        assertEquals(true, disk.getJSONObject("other").opt("storyAware"))
        assertEquals(false, disk.getJSONObject(key).opt("storyAware"))
        val cold = SkipTimestampStore(file)
        assertEquals(store.entry(key), cold.entry(key))
        assertEquals(store.entry("other"), cold.entry("other"))
    }

    @Test fun compatibleSpansRetainEvidenceAcrossReopenAndLegacyRowsKeepTheirShape() = runBlocking {
        val file = directory.newFile()
        val direct = "skipdb:v3:tt1234567:1:2:3600:3600000"
        val legacy = "vortx:tt1234567:1:2:3600"
        val now = System.currentTimeMillis()
        file.writeText("""{
            "$direct":{"fetchedAt":$now,"introEstimateMs":12500,"spans":[
                {"kind":"recap","startMs":-2000,"endMs":16000,"confidence":0.42},
                {"kind":"credits","startMs":3000000,"endMs":null,"confidence":0}
            ]},
            "$legacy":{"fetchedAt":$now,"spans":[{"kind":"intro","startMs":0,"endMs":19000}]}
        }""")
        val first = SkipTimestampStore(file)
        val entry = requireNotNull(first.entry(direct))
        first.store(entry, direct)
        val persisted = JSONObject(file.readText())
        val spans = persisted.getJSONObject(direct).getJSONArray("spans")
        assertEquals(0.42, spans.getJSONObject(0).getDouble("confidence"), 0.0)
        assertEquals(0.0, spans.getJSONObject(1).getDouble("confidence"), 0.0)
        assertEquals(false, persisted.getJSONObject(legacy).getJSONArray("spans").getJSONObject(0).has("confidence"))
        val reopened = SkipTimestampStore(file)
        assertEquals(entry, reopened.entry(direct))
        assertEquals(12500, reopened.introEstimate(direct))
        assertEquals(listOf(StoredSpan("intro", 0, 19000)), reopened.entry(legacy)?.spans)
    }

    @Test fun malformedDirectCacheEvidenceCannotBecomeHighConfidenceOrANegativeEntry() = runBlocking {
        val file = directory.newFile()
        val direct = "skipdb:v3:tt1234567:1:2:3600:3600000"
        val custom = "customskip:v3:mirrorhash:tt1234567:1:2:3600:3600000"
        val missing = "skipdb:v2:tt1234567:1:3:3600"
        val now = System.currentTimeMillis()
        val bad = """{"kind":"intro","startMs":0,"endMs":19000,"confidence":"0.2"},
            {"kind":"intro","startMs":0,"endMs":19000,"confidence":null},
            {"kind":"intro","startMs":0,"endMs":19000,"confidence":-1},
            {"kind":"intro","startMs":0,"endMs":19000,"confidence":true},
            {"kind":"intro","startMs":0,"endMs":19000,"confidence":1.2},
            {"kind":"intro","startMs":"bad","endMs":19000,"confidence":0.5},
            {"kind":"intro","startMs":null,"endMs":19000,"confidence":0.5},
            {"kind":"intro","startMs":0,"endMs":2147483648,"confidence":0.5},
            {"kind":"intro","startMs":0,"endMs":1.5,"confidence":0.5},
            {"kind":"unknown","startMs":0,"endMs":19000,"confidence":0.5},
            {"kind":"intro","startMs":0,"confidence":0.5},
            {"kind":"intro","startMs":0,"endMs":19000}"""
        file.writeText("""{
            "$direct":{"fetchedAt":$now,"spans":[$bad]},
            "$custom":{"fetchedAt":$now,"spans":[$bad,{"kind":"credits","startMs":3000000,"endMs":null,"confidence":0.8}]},
            "$missing":{"fetchedAt":$now,"spans":[]}
        }""")
        val reopened = SkipTimestampStore(file)
        assertNull(reopened.entry(direct))
        assertEquals(listOf("credits"), reopened.entry(custom)?.spans?.map { it.kind })
        assertEquals(emptyList<StoredSpan>(), reopened.entry(missing)?.spans)
    }

    @Test fun promptOnlyLegacyEntriesAndProtectedScenesSurviveDiskReplay() = runBlocking {
        val file = directory.newFile()
        val key = "skipdb:v3:tt1234567:1:2:100:100000"
        val rows = listOf(StoredSpan("intro", 0, 15000, 0.75, releaseMatched = true),
            StoredSpan("credits", 75000, 100000, 0.9),
            StoredSpan("post_credit", 88521, null, 0.6))
        SkipTimestampStore(file).store(SkipTimestampStore.Entry(System.currentTimeMillis(), rows), key)
        assertEquals(rows, SkipTimestampStore(file).entry(key)?.spans)
    }
}
