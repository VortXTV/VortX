package com.vortx.android.engine

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ArchiveSourceTest {
    private val keys = listOf("rarUrls", "zipUrls", "7zipUrls", "tgzUrls", "tarUrls")
    private val parts get() = JSONArray("""[["opaque-first",31],["opaque-next"],["opaque-last",null]]""")
    private fun movie(label: String) = JSONObject().put("url", "https://media.invalid/$label.mp4").put("name", label)
    private fun ready(content: Any) = JSONObject().put("type", "Ready").put("content", content)
    private fun groups(vararg rows: JSONObject) = EngineState.parseStreamGroups(JSONObject().apply {
        for ((lane, name) in listOf("metaStreams" to "one", "streams" to "two")) {
            val request = JSONObject().put("base", "https://$name.invalid/manifest.json")
            put(lane, JSONArray().put(JSONObject().put("request", request).put("content", ready(JSONArray(rows.toList())))))
        }
    }.toString())

    @Test fun mixedAndNullClaimsAreInertBeforeReadingTransport() {
        for (key in keys) {
            val mixed = movie("private").put(key, JSONObject.NULL).put("infoHash", "a".repeat(40))
                .put("fileIdx", 0).put("ytId", "abcdefghijk").put("externalUrl", "private")
                .put("nzbUrl", "https://private.invalid/t.nzb").put("vortxProvider", "private")
                .put("behaviorHints", JSONObject("""{"proxyHeaders":{"request":{"X-Test":"private"}}}"""))
            val sources = groups(movie("left"), mixed, mixed, movie("right"))
            assertEquals(2, sources.size)
            for (group in sources) {
                val rows = group.streams
                assertEquals(4, rows.size)
                assertEquals(listOf("left", "right"), rows.mapNotNull { if (it.url == null) null else it.title })
                val row = rows[1]
                assertTrue(row.title.contains("archive") && row.description.orEmpty().contains("conflicting"))
                assertFalse(row.id == rows[2].id || row.toString().contains("private"))
                assertTrue(row.requestHeaders.isEmpty() && row.streamSubtitles.isEmpty())
                assertNull(row.playableUrl(true))
                assertNull(nativeDirectPlayable(row))
                assertNull(nativeDirectPlayable(row.copy(url = "https://private.invalid/forged.mp4")))
                assertNull(row.copy(ytId = "abcdefghijk").playableUrl(true))
                assertFalse(row.isTorrent || row.isUsenet || row.isYouTubeTrailer)
                assertNull(row.externalUrl)
                assertNull(row.fileIdx)
            }
            mixed.put("fileIdx", "not-an-index").put("fileMustInclude", JSONArray().put("["))
            assertEquals(3, groups(movie("left"), mixed, movie("right")).first().streams.size)
        }
    }

    @Test fun manualListRetainsRowsButWatchQualityAndTrailerIgnoreThem() {
        val declared = keys.map { JSONObject().put(it, parts) }
        val archive = groups(*declared.toTypedArray())
        assertEquals(10, StreamRanking.rankedGroups(archive).sumOf { it.streams.size })
        assertNull(StreamRanking.best(archive))
        assertTrue(StreamRanking.resolutionOptions(archive).isEmpty())
        assertTrue(StreamRanking.qualityOptions(archive).isEmpty())
        assertTrue(StreamRanking.tiers(archive).isEmpty())
        assertTrue(StreamRanking.variantOptions(archive, "Others").isEmpty())
        assertTrue(StreamRanking.rankedFlat(archive).isEmpty())
        assertEquals("right", StreamRanking.best(groups(declared.first(), movie("right")))?.title)
        val trailers = JSONArray().put(JSONObject().put("zipUrls", JSONObject.NULL).put("ytId", "private"))
            .put(JSONObject().put("ytId", "ordinary"))
        val metadata = JSONObject().put("id", "tt123").put("name", "Movie").put("type", "movie").put("trailerStreams", trailers)
        val detail = JSONObject().put("metaItems", JSONArray().put(JSONObject().put("content", ready(metadata))))
        assertEquals("ordinary", EngineState.parseMetaDetail(detail.toString())?.trailerYouTubeId)
    }

    @Test fun rejectInvalidAndOverBudgetParts() {
        val invalid = listOf(JSONObject.NULL, JSONArray(), JSONArray("""[["x",0]]"""), JSONArray("""[["x","1"]]"""),
            JSONArray("""[["x",1,2]]"""), JSONArray("""[["x"],["x"]]"""), JSONArray("""[[" x"]]"""),
            JSONArray(listOf(listOf("x".repeat(8193)))), JSONArray((0..128).map { listOf(it.toString()) }),
            JSONArray((0..8).map { listOf(it.toString() + "x".repeat(8191)) }))
        val rows = groups(*invalid.map { JSONObject().put("rarUrls", it) }.toTypedArray()).first().streams
        assertEquals(invalid.size, rows.size)
        assertTrue(rows.all { it.description.orEmpty().contains("invalid") && it.archive?.lengths?.isEmpty() == true })
    }

    @Test fun noImplicitMemberOrExecutableFilter() {
        val rows = groups(
            JSONObject().put("rarUrls", parts).put("fileIdx", 0).put("fileMustInclude", JSONArray()),
            JSONObject().put("7zipUrls", parts), JSONObject().put("zipUrls", parts),
            JSONObject().put("tgzUrls", parts).put("fileIdx", 65536),
            JSONObject().put("tarUrls", parts).put("fileMustInclude", JSONArray().put("[private")),
            JSONObject().put("rarUrls", parts).put("zipUrls", JSONObject.NULL),
            JSONObject().put("rarUrls", parts).put("behaviorHints", JSONObject("""{"vortx":{"fileIdx":1}}""")),
        ).first().streams
        assertEquals(0, rows[0].archive?.member)
        assertNull(rows[1].archive?.member)
        assertEquals(listOf(31L, null, null), rows[0].archive?.lengths)
        val reasons = listOf("cannot open", "cannot open", "format", "filter or file", "filter or file", "conflicting", "conflicting")
        assertEquals(reasons.size, rows.size)
        for ((i, reason) in reasons.withIndex()) {
            assertTrue(rows[i].description.orEmpty().contains(reason))
            assertFalse(rows[i].toString().contains("opaque") || rows[i].toString().contains("private"))
        }
    }
}
