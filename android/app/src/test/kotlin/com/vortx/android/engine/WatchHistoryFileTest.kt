package com.vortx.android.engine

import com.vortx.android.engine.WatchHistoryFile.Entry
import com.vortx.android.engine.WatchHistoryFile.Format
import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WatchHistoryFileTest {
    private val past = Instant.parse("2026-12-01T02:03:04Z").epochSecond
    private val episode = Entry("series", "tt0903747", "tt0903747:1:2", "Breaking Bad", past, true, 0, 2600000, 1)
    private val movie = Entry("movie", "tt004", "tt004", "Café, \"映画\"\r\n🎬", past - 35, false, 1921, 150000, 0)
    private val csv = "type,metaId,videoId,title,watchedAt,watched,offsetMs,durationMs,timesWatched\r\n" +
        "series,tt0903747,tt0903747:1:2,Breaking Bad,2026-12-01T02:03:04Z,true,0,2600000,1\r\n"
    private val json = """{"format":"vortx.watch-history","version":1,"entries":[{"type":"series","metaId":"tt0903747","videoId":"tt0903747:1:2","title":"Breaking Bad","watchedAt":"2026-12-01T02:03:04Z","watched":true,"offsetMs":0,"durationMs":2600000,"timesWatched":1}]}"""
    private fun read(text: String) = WatchHistoryFile.read(text.byteInputStream(), past)
    private fun encoded(rows: List<Entry>, format: Format) = WatchHistoryFile.encode(rows, format, past)
    private fun rejects(block: () -> Unit) {
        try { block(); fail("Expected an invalid history file to be refused") } catch (_: Exception) { }
    }

    @Test fun canonicalFormatsAreInteroperableAndRetainEpisodeIdentity() {
        for (source in listOf(csv, json, "\uFEFF$csv", "\uFEFF$json", json.replace("04Z", "04.321Z"))) {
            assertEquals(listOf(episode), read(source).entries)
        }
        for (format in Format.entries) {
            val bytes = encoded(listOf(episode, movie), format)
            val table = WatchHistoryFile.read(ByteArrayInputStream(bytes), past)
            assertEquals(listOf(episode, movie), table.entries)
            assertEquals(0, table.skipped)
            val text = bytes.toString(Charsets.UTF_8)
            if (format == Format.CSV) assertTrue(text.startsWith(csv.substringBefore("\r\n") + "\r\n"))
            else assertEquals("vortx.watch-history", JSONObject(text).getString("format"))
        }
    }

    @Test fun sharedAppleAndroidAndWebHistoryExamplesAgreeOnIdentityAndPlaybackEvidence() {
        val directory = listOf(".", "..", "../..").map { File(it, "tests/fixtures/portable-history") }
            .first { it.isDirectory }
        fun fixture(name: String) = File(directory, name).readText()
        val rows = JSONObject(fixture("shared-expected.json")).getJSONArray("entries")
        val expected = (0 until rows.length()).map { index ->
            val row = rows.getJSONObject(index)
            Entry(row.getString("type"), row.getString("metaId"), row.getString("videoId"),
                row.getString("title"), Instant.parse(row.getString("watchedAt")).epochSecond,
                row.getBoolean("watched"), row.getLong("offsetMs"), row.getLong("durationMs"), row.getInt("timesWatched"))
        }
        assertEquals(5, expected.size)
        for (name in listOf("shared-valid.json", "shared-valid.csv")) {
            val result = read(fixture(name))
            assertEquals(1, result.skipped)
            assertEquals(expected, result.entries)
            for (format in Format.entries) {
                val restored = WatchHistoryFile.read(encoded(result.entries, format).inputStream(), past)
                assertEquals(0, restored.skipped)
                assertEquals(expected, restored.entries)
            }
        }
        val invalid = JSONObject(fixture("shared-invalid.json"))
        fun refuse(entries: JSONArray) {
            val document = JSONObject().put("format", "vortx.watch-history").put("version", 1).put("entries", entries)
            rejects { read(document.toString()) }
        }
        val singles = invalid.getJSONArray("rows")
        assertTrue(singles.length() >= 30)
        repeat(singles.length()) { refuse(JSONArray().put(singles.getJSONObject(it))) }
        val pairs = invalid.getJSONArray("pairs")
        assertTrue(pairs.length() >= 2)
        repeat(pairs.length()) {
            val pair = pairs.getJSONArray(it)
            assertEquals(2, pair.length())
            refuse(pair)
            refuse(JSONArray().put(pair.getJSONObject(1)).put(pair.getJSONObject(0)))
        }
    }

    @Test fun offlineTraktHistoryValidatesEveryRowAndCountsDistinctPlays() {
        val directory = listOf(".", "..", "../..").map { File(it, "tests/fixtures/portable-history") }
            .first { it.isDirectory }
        fun fixture(name: String) = File(directory, name).readText()
        fun parse(body: String) = WatchHistoryFile.readTrakt(body.byteInputStream(), past)
        val file = fixture("trakt-v1.json")
        val expected = JSONObject(fixture("trakt-v1-expected.json"))
        val selection = parse(file)
        assertEquals(expected.getInt("duplicates"), selection.duplicates)
        assertEquals(expected.getInt("unavailable"), selection.skipped)
        val rows = expected.getJSONArray("entries")
        assertEquals((0 until rows.length()).map { index ->
            val row = rows.getJSONObject(index)
            Entry(row.getString("type"), row.getString("metaId"), row.getString("videoId"), row.getString("title"),
                Instant.parse(row.getString("watchedAt")).epochSecond, true, 0, 0, row.getInt("timesWatched"))
        }, selection.entries)
        rejects { read(file) }
        rejects { parse(json) }
        val bad = JSONArray(fixture("trakt-v1-invalid.json"))
        repeat(bad.length()) { index ->
            assertTrue("Accepted unsafe row $index", runCatching { parse(bad.getString(index)) }.isFailure)
        }
        val one = """{"type":"movie","watched_at":"2024-02-29T12:00:00Z","movie":{"ids":{"imdb":"tt0000101"},"title":"Tea"}}"""
        assertThrows(WatchHistoryFile.Limit::class.java) { parse("[" + "$one,".repeat(50_000) + "$one]") }
    }

    @Test fun trackerRejectsDistinctRawUnitsThatCollapseToOneProfileAlias() {
        val first = movie.copy(metaId = "tt0000101", videoId = "tt0000101")
        val second = movie.copy(metaId = "tt0000102", videoId = "tt0000102")
        val linked = JSONObject("""{"resumeVault":{"aliases":{"tt0000101":"tt0000102"}}}""")
        val index = NativeResumeIndex(linked)
        val rows = listOf(first, second)
        assertEquals(1, WatchHistoryFile.linkedRows(rows, index).size)
        rejects { WatchHistoryFile.linkedRows(rows, index, linked) }
        for (target in listOf("id:22", "tt0000101")) {
            val library = JSONObject("""{"resumeVault":{"aliases":{"tt0000101":"tmdb:11","tmdb:11":"$target"}},
                "watchLog":{"id:22":{"removed_at":1800000000}}}""")
            val before = library.toString()
            rejects { WatchHistoryFile.linkedRows(listOf(first), NativeResumeIndex(library), library) }
            assertEquals(before, library.toString())
        }
    }

    @Test fun csvSpreadsheetTextEscapesAreReversible() {
        for (title in listOf("=1+2", "   +a", " -7", "@voice", "\tFormula", "\nShift", "'Title", "'=case", "  'quoted")) {
            val text = encoded(listOf(episode.copy(title = title)), Format.CSV).toString(Charsets.UTF_8)
            assertTrue(text.contains("'$title"))
            assertEquals(title, read(text).entries.single().title)
        }
    }

    @Test fun allFormatsRejectPrivateSchemesAndPrototypeKeysWithoutDiscardingOrdinaryTitles() {
        val schemes = listOf("magnet", "file", "http", "https", "data", "stremiox", "vortx")
        for (scheme in schemes) {
            for (title in listOf("  " + scheme.uppercase() + ":private", "$scheme:", "$scheme: ?xt", "$scheme: /path")) {
                rejects { read(json.replace(episode.title, title)) }
                rejects { read(csv.replace(episode.title, title)) }
                rejects { encoded(listOf(episode.copy(title = title)), Format.CSV) }
            }
            for (id in listOf(scheme.uppercase(), "$scheme:42")) {
                rejects { read(json.replace(episode.metaId, id)) }
                rejects { read(csv.replace(episode.metaId, id)) }
            }
        }
        for (key in listOf("__proto__", "prototype", "constructor", "hasOwnProperty", "isPrototypeOf",
            "propertyIsEnumerable", "toLocaleString", "toString", "valueOf", "__defineGetter__",
            "__defineSetter__", "__lookupGetter__", "__lookupSetter__")) {
            rejects { read(csv.replace(episode.metaId, "addon:$key")) }
            rejects { read(json.replace(episode.metaId, "addon:$key")) }
        }
        for (title in listOf("Magnet: A Story", "File:  9 Lives", "Data Science", "The Magnet: ?")) {
            assertEquals(title, read(csv.replace(episode.title, title)).entries.single().title)
            assertEquals(title, read(json.replace(episode.title, title)).entries.single().title)
        }
        assertEquals("addon:ToString", read(json.replace(episode.metaId, "addon:ToString")).entries.single().metaId)
        rejects { read(json.replace(episode.title, "prefix custom://private")) }
    }

    @Test fun importRejectsAValidEnvelopeWithNoRows() {
        rejects { read(csv.substringBefore("\r\n") + "\r\n") }
        rejects { read(JSONObject(json).put("entries", JSONArray()).toString()) }
    }

    @Test fun malformedOrAmbiguousDataRejectsTheWholeFile() {
        for (text in listOf(json + "extra", json.replace("version\":1", "version\":2"),
            json.replace("true", "\"true\""), json.replace("2600000", "2.5"), json.replace("2600000", "1e3"),
            json.replace("true", "false"), json.replace("watched\":true", "watched\":true,\"watched\":false"),
            json.replace("tt0903747:1", "tt0903748:1"), json.replace("tt0903747:1", "tt0903747::1"),
            json.replace("series", "movie"), json.replace("tt0903747", "constructor"),
            json.replace("tt0903747", "https://example.invalid"), json.replace("Breaking Bad", "\\u0000"),
            json.replace("Breaking Bad", "🐝".repeat(257)), json.replace("2026-12-01", "2026-11-31"),
            json.replace("02:03:04", "24:00:00"), json.replace("2026-12-01", "2026-12-03"),
            json.replace("offsetMs\":0", "offsetMs\":2600001"), json.replace("2600000", "31536000001"),
            csv + "movie,tt000,tt000", csv.replace("Breaking Bad", "\"Broken"), csv.replace("Breaking Bad", "Ab\"c"),
            csv.replace("2600000", "00-12"), csv.replace("true", "TRUE"), csv.replace("04Z", "04Zx"))) {
            rejects { read(text) }
        }
        rejects { WatchHistoryFile.read(ByteArrayInputStream(byteArrayOf(0xc3.toByte(), 0x28)), past) }
        val endless = object : InputStream() {
            var consumed = 0
            override fun read(): Int = 32.also { consumed++ }
            override fun read(b: ByteArray, off: Int, len: Int): Int {
                b.fill(32, off, off + len); consumed += len; return len
            }
        }
        rejects { WatchHistoryFile.read(endless, past) }
        assertTrue(endless.consumed in 1..(16 * 1024 * 1024 + 1))
    }

    @Test fun importBoundariesApplyBeforeDeduplicationAndBeforePublishing() {
        val row = csv.substringAfter("\r\n")
        rejects { read(csv + row.repeat(50_000)) }
        val exactLimit = json.padEnd(16 * 1024 * 1024, ' ')
        assertEquals(listOf(episode), read(exactLimit).entries)
        rejects { read(exactLimit + ' ') }
        val exactTitle = episode.copy(title = "=" + "x".repeat(1023))
        for (format in Format.entries) {
            assertEquals(exactTitle, WatchHistoryFile.read(encoded(listOf(exactTitle), format).inputStream(), past).entries.single())
        }
    }

    @Test fun newerEventsWinWithoutCountingDuplicatesOrDowngradingOnTies() {
        val older = csv.substringAfter("\r\n").replace("02:03:04", "02:01:01")
        val same = csv.substringAfter("\r\n").replace("true,0", "false,15")
        val result = read(csv + older + same)
        assertEquals(2, result.skipped)
        assertEquals(listOf(episode), result.entries)
        val newer = read(csv + same.replace("02:03:04", "02:03:05"))
        assertEquals(movie.timesWatched, newer.entries.single().timesWatched)
        assertEquals(15L, newer.entries.single().offsetMs)
        rejects { read(csv + same.replace("tt0903747,", "tt0903747:1,")) }
    }

    @Test fun projectionIncludesCompletedAndPartialUnitsButNoPrivateMetadataOrEmptyUpNext() {
        val completed = JSONObject(json).getJSONArray("entries").getJSONObject(0)
            .put("updatedAt", past).put("name", episode.title).put("poster", "https://example.invalid/private")
        val partial = JSONObject(completed.toString()).put("videoId", "tt0903747:1:3")
            .put("offsetMs", 1200).put("watched", false).put("updatedAt", past - 1)
        val projection = JSONObject().put("history", JSONArray().put(completed).put(JSONObject().put("metaId", "bad/id")))
            .put("continueWatching", JSONArray().put(completed).put(partial))
        val result = WatchHistoryFile.project(projection, past)
        assertEquals(1, result.skipped)
        assertEquals(listOf(episode, episode.copy(videoId = "tt0903747:1:3", watched = false,
            offsetMs = 1200, timesWatched = 0, watchedAt = past - 1)), result.entries)
        val output = encoded(result.entries, Format.JSON).toString(Charsets.UTF_8)
        assertFalse(output.contains("https://"))
        assertFalse(output.contains("poster"))
    }

    @Test fun aCompletedRowNeverBorrowsAnotherWatchOrAnInvalidPlayhead() {
        val complete = JSONObject(json).getJSONArray("entries").getJSONObject(0)
            .put("updatedAt", past).put("name", episode.title)
        val projection = JSONObject().put("history", JSONArray().put(complete)).put("continueWatching", JSONArray())
        fun playhead(watchedAt: Long, resumeAt: Long, offset: Long): Long {
            val signal = JSONObject().put("watched_at", watchedAt).put("resume_at", resumeAt).put("resume_ms", offset)
            val library = JSONObject().put("watchLog", JSONObject().put(episode.videoId, signal))
            return WatchHistoryFile.project(projection, past, library).entries.single().offsetMs
        }
        assertEquals(300L, playhead(past, past, 300))
        assertEquals(0L, playhead(past - 1, past, 300))
        assertEquals(0L, playhead(past, past + 1, 300))
        assertEquals(0L, playhead(past, past, episode.durationMs + 1))
    }

    @Test fun scopedTitleMetadataCompletesSparseRowsAndFencesProtectRemovedOrResetResumes() {
        val completed = JSONObject("""{"metaId":"tt9","name":"tt9","offsetMs":0,"watched":true,
            "durationMs":0,"timesWatched":1}""").put("updatedAt", past)
        val projection = JSONObject().put("history", JSONArray().put(completed))
            .put("continueWatching", JSONArray())
        val points = JSONObject()
        val contexts = JSONObject().put("tt9", JSONObject().put("metaId", "tt9").put("durationMs", 150000))
        val log = JSONObject()
        fun pause(id: String) {
            val meta = id.substringBefore(':')
            points.put(id, JSONObject().put("updatedAt", past).put("offsetMs", 2900).put("durationMs", 0))
            contexts.put(id, JSONObject().put("metaId", meta).put("videoId", id)
                .put("name", meta).put("durationMs", 75000))
        }
        for (id in listOf("tt9:1:1", "tt9:1:2", "tt9:1:3", "tt10:1:2", "tt11:2:1", "tt12:1:1")) pause(id)
        log.put("tt9:1:2", JSONObject().put("removed_at", past + 1))
        log.put("tt9:1:3", JSONObject().put("reset_at", past))
        log.put("tt10", JSONObject().put("removed_at", past + 1))
        log.put("tt11", JSONObject().put("reset_at", past + 1))
        log.put("tt12:1:1", JSONObject().put("watched_at", past + 1))
        projection.put("resumeById", points)
        val saved = JSONObject("""{"kind":"standard","type":"series","id":"tt9","name":"Series"}""")
        val library = JSONObject().put("items", JSONArray().put(saved)).put("watchLog", log).put("watchContexts", contexts)
        val result = WatchHistoryFile.project(projection, past, library)
        assertEquals(0, result.skipped)
        assertEquals(listOf(
            Entry("series", "tt9", "tt9", "Series", past, true, 0, 150000, 1),
            Entry("series", "tt9", "tt9:1:1", "Series", past, false, 2900, 75000, 0),
        ), result.entries)
    }

    @Test fun exportKeepsOneRawVideoPerLinkedResumeAndHonoursAliasDismissals() {
        val contexts = JSONObject()
        val points = JSONObject()
        val aliases = JSONObject().put("tmdb:123", "tt123").put("tmdb:123:1:9", "tt123:2:4")
        val library = JSONObject().put("watchContexts", contexts)
            .put("resumeVault", JSONObject().put("aliases", aliases))
        val index = NativeResumeIndex(library)
        assertEquals("tt123:2:4", index.key("tmdb:123:1:9"))
        assertEquals("tt123:1:1", index.key("tmdb:123:1:1"))
        for (suffix in listOf(":1", ":special:1", ":1:", "::2", ":１:2", ":1:2:3")) {
            val raw = "tmdb:123$suffix"
            assertEquals(raw, index.key(raw))
        }
        for (id in listOf("tmdb:123", "tt123")) for (episode in 1..2) {
            val unit = "$id:1:$episode"
            contexts.put(unit, JSONObject().put("metaId", id).put("videoId", unit).put("name", "Series"))
            points.put(unit, JSONObject().put("updatedAt", past).put("offsetMs", 2500))
        }
        val active = JSONObject("""{"metaId":"tmdb:123","videoId":"tmdb:123:1:1","type":"series","name":"Series",
            "watched":false,"offsetMs":2500,"durationMs":0,"timesWatched":0}""").put("updatedAt", past)
        val projection = JSONObject().put("history", JSONArray()).put("continueWatching", JSONArray().put(active))
            .put("resumeById", points)
        val result = WatchHistoryFile.project(projection, past, library)
        assertEquals(2, result.entries.size)
        assertEquals("tmdb:123:1:1", result.entries.first().videoId)
        for (newest in listOf("tmdb:123:1:2", "tt123:1:2")) {
            points.getJSONObject(newest).put("updatedAt", past + 1).put("offsetMs", 7500)
            val exported = WatchHistoryFile.project(projection, past, library)
            assertEquals(newest, exported.entries.last().videoId)
            assertEquals(7500L, exported.entries.last().offsetMs)
            points.getJSONObject(newest).put("updatedAt", past).put("offsetMs", 2500)
        }
        library.put("watchLog", JSONObject().put("tt123:1:2", JSONObject().put("removed_at", past + 1)))
        assertEquals(result.entries.first(), WatchHistoryFile.project(projection, past, library).entries.single())
    }

    @Test fun phoneAndTvExposeTheSameScopedPickerAndConfirmation() {
        fun source(path: String): String {
            val name = "src/main/kotlin/com/vortx/android/$path.kt"
            return listOf(name, "app/$name", "android/app/$name").map(::File).first(File::isFile).readText()
        }
        val settings = source("ui/screens/WatchHistoryTransfer")
        assertTrue(source("ui/screens/LibraryTransferScreen").contains("WatchHistoryTransfer("))
        assertTrue(source("ui/tv/TvSettingsScreen").contains("WatchHistoryTransferScreen("))
        for (token in listOf("CreateDocument(", "OpenDocument(", "ActivityNotFoundException",
            "confirmButton", "openOutputStream(uri, \"wt\")", "prepareImport(", "commit(")) {
            assertTrue(token, settings.contains(token))
        }
    }
}
