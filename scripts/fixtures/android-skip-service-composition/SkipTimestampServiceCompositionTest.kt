package com.vortx.android.skip

import android.content.Context
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

// Full actual service/helper/models; synthetic collaborators are explicitly supplied by the runner.
class SkipTimestampServiceCompositionTest {
    private val intro = "https://api.theintrodb.org/v4/media?"
    private val vortx = "https://skip.vortx.tv/skip?"
    private val community = "https://api.skipdb.tv/api/segments?"
    private val custom = "https://mirror.example/api/segments?"
    private val cache: SkipTimestampStore get() = requireNotNull(SkipTimestampService.storeOrNull())
    private val media = """{"tvdb_id":101,"type":"movie","intro":[{"start_ms":null,"end_ms":90000}],"credits":[{"start_ms":3400000,"end_ms":null}]}"""

    @Before fun reset() {
        // Actual init owns the private singleton; reset only the synthetic cache it created.
        SkipTimestampService.init(Context())
        cache.reset()
        SkipHttp.reset()
        android.util.Log.messages.clear()
        SkipConfig.reset()
        CustomSkipProvider.reset()
        AniSkipService.reset()
    }

    private fun count(prefix: String) = SkipHttp.requests.count { it.url.startsWith(prefix) }
    private fun candidate(kind: SkipSegment.Kind, start: Double, end: Double, confidence: Double = 0.9) =
        SegmentCandidate(kind, start, end, SegmentCandidate.Source.CROWD_API, confidence)

    @Test fun legacyEntriesRefreshOnceAndStayManualForOnlyThisCutOffline() = runBlocking {
        SkipConfig.provider = "both"
        CustomSkipProvider.base = "https://mirror.example"
        CustomSkipProvider.hostname = "mirror.example"
        val worker = "vortx:v2:tt1234567:1:2:102000"
        val direct = "skipdb:v3:tt1234567:1:2:102:102000"
        val legacy = SkipTimestampStore.Entry(1L, emptyList(), storyAware = false)
        val local = SegmentCandidate(SkipSegment.Kind.CREDITS, 75.0, 102.0, SegmentCandidate.Source.CHAPTER, 1.0)
        val old = listOf(StoredSpan("intro", 0, 10000, 0.9), StoredSpan("credits", 75000, 102000, 0.9))
        cache.seed(worker, legacy)
        cache.seed(direct, legacy.copy(spans = old))
        cache.seed("introdb:v4:imdb_id=tt1234567:tv:1:2:102000", legacy)
        cache.seed("customskip:v3:$mirrorHash:tt1234567:1:2:102:102000", legacy)
        SkipHttp.reply(intro, 503)
        SkipHttp.reply(custom, 503)
        suspend fun lookup(seconds: Double = 102.0) = SkipTimestampService.candidates("tt1234567", 1, 2, seconds)
        val offline = SegmentResolver.timeline(lookup() + local, 102.0)
        assertEquals(listOf(10.0, 102.0), offline.segments.map { it.end })
        assertTrue(offline.segments.all { it.manualOnly })
        assertTrue(offline.holdsAdvance(101000))
        assertTrue(lookup(102.001).isEmpty())
        SkipHttp.reset()
        val fresh = """{"segments":{"post_credit":{"start_ms":90001,"end_ms":96000}}}"""
        SkipHttp.reply(vortx, 200, fresh)
        SkipHttp.reply(custom, 200, fresh)
        SkipHttp.reply(community, 404)
        SkipHttp.reply(intro, 200, """{"tvdb_id":101,"type":"tv","post_credit":[{"start_ms":90001,"end_ms":96000}]}""")
        repeat(2) {
            val refreshed = lookup()
            assertEquals(3, refreshed.size)
            val next = SegmentResolver.timeline(refreshed + local, 102.0)
            assertEquals(listOf(90.001), next.segments.map { it.end })
            assertFalse(next.segments.single().manualOnly)
            assertEquals(96.0, next.protectedUntil, 0.0)
        }
        assertEquals(listOf(1, 1, 1, 1), listOf(vortx, custom, intro, community).map(::count))
        assertTrue(cache.snapshot().values.all { it.storyAware })
    }

    @Test fun exactZeroEvidenceStaysManualOnEveryWarmRead() = runBlocking {
        SkipConfig.provider = "skipdb"
        SkipHttp.reply(community, 200,
            """{"segments":{"intro":{"start_ms":1000,"end_ms":25000,"match":"exact","confidence":0}}}""")
        repeat(2) {
            val records = SkipTimestampService.candidates("tt1234567", 1, 2, 105.0)
            assertTrue(records.single().releaseMatched)
            assertTrue(SegmentResolver.resolve(records, 105.0).single().manualOnly)
        }
        assertEquals(1, count(community))
    }

    @Test fun brokenStoriesDoNotPromoteAnAutomaticTailOrEraseValidSiblings() = runBlocking {
        SkipConfig.provider = "both"
        val local = SegmentCandidate(SkipSegment.Kind.CREDITS, 75.0, 100.0, SegmentCandidate.Source.CHAPTER, 1.0)
        val bad = listOf("""{"start_ms":-1,"end_ms":96000}""", """{"start_ms":"bad","end_ms":96000}""",
            """{"start_ms":95000,"end_ms":85000}""")
        for (scene in bad) {
            val payload = """{"segments":{"intro":{"start_ms":0,"end_ms":10000,"match":"exact"},"post_credit":$scene}}"""
            SkipHttp.reply(vortx, 200, payload)
            SkipHttp.reply(community, 200, payload)
            SkipHttp.reply(intro, 200,
                """{"tvdb_id":101,"type":"movie","intro":[{"start_ms":0,"end_ms":10000}],"post_credit":[$scene,{"start_ms":93000,"end_ms":null}]}""")
            val rows = SkipTimestampService.candidates("tt1234567", 1, 2, 110.0)
            assertEquals(3, rows.count { it.kind == SkipSegment.Kind.INTRO })
            val plan = SegmentResolver.timeline(rows + local, 110.0)
            assertEquals(listOf(10.0, 93.0), plan.segments.map { it.end })
            assertFalse(plan.segments.first().manualOnly)
            assertTrue(plan.segments.last().manualOnly)
            assertTrue(cache.snapshot().isEmpty())
        }
        SkipConfig.provider = "skipdb"
        SkipHttp.reply(vortx, 503)
        SkipHttp.reply(community, 200, """{"segments":{"post_credit":{"start_ms":-1,"end_ms":96000,"match":"out-of-range"}}}""")
        assertTrue(SkipTimestampService.candidates("tt1234567", 1, 2, 113.0).isEmpty())
    }

    @Test fun malformedV4OpeningCannotHideACurrentStory() = runBlocking {
        SkipHttp.reply(intro, 200,
            """{"tvdb_id":101,"type":"movie","intro":[{"start_ms":"bad","end_ms":12000}],"post_credit":[{"start_ms":91000,"end_ms":97000}]}""")
        val rows = SkipTimestampService.candidates("tvdb:101", null, null, 114.0)
        assertEquals(97.0, SegmentResolver.timeline(rows, 114.0).protectedUntil, 0.0)
    }

    @Test fun invalidWorkerPayloadCannotTurnAnOldSceneGapIntoAConfirmedMiss() = runBlocking {
        SkipConfig.provider = "skipdb"
        val key = "vortx:v2:tt1234567:1:2:102000"
        val prior = SkipTimestampStore.Entry(1L, emptyList(), storyAware = false)
        cache.seed(key, prior)
        SkipHttp.reply(vortx, 200, """{"segments":{"intro":{"start_ms":"bad"}}}""")
        val result = SkipTimestampService.candidates("tt1234567", 1, 2, 102.0)
        assertTrue(SegmentResolver.timeline(result, 102.0).holdsAdvance(98000))
        assertEquals(prior, cache.snapshot()[key])
    }

    @Test fun invalidatedLegacyDataStaysGoneDuringAnOfflineUpgrade() = runBlocking {
        SkipConfig.provider = "skipdb"
        val key = "skipdb:v3:tt1234567:1:2:102:102000"
        cache.seed(key, SkipTimestampStore.Entry(1L, listOf(StoredSpan("intro", 0, 10000, 0.9)), storyAware = false))
        SkipHttp.onRequest = { if (it.startsWith(community)) cache.invalidate(key) }
        assertTrue(SkipTimestampService.candidates("tt1234567", 1, 2, 102.0).isEmpty())
        assertFalse(cache.snapshot().containsKey(key))
    }

    @Test fun `media 200 maps nullable milliseconds and reuses its exact v4 cache entry`() = runBlocking {
        SkipHttp.reply(intro, 200, media)
        val expected = listOf(candidate(SkipSegment.Kind.INTRO, 0.0, 90.0),
                              candidate(SkipSegment.Kind.CREDITS, 3400.0, 3600.25))
        assertEquals(expected, SkipTimestampService.candidates("tvdb:101", null, null, 3600.25))
        val key = "introdb:v4:tvdb_id=101:movie:3600250"
        assertEquals(listOf(key), cache.writes.map { it.first })
        assertEquals(listOf(StoredSpan("intro", null, 90000), StoredSpan("credits", 3400000, null)),
                     cache.snapshot().getValue(key).spans)
        assertEquals(expected, SkipTimestampService.candidates("tvdb:101", null, null, 3600.25))
        assertEquals(1, count(intro))
        assertEquals(1, cache.writes.size)
        assertEquals(SkipHttp.Request("GET", intro + "tvdb_id=101&duration_ms=3600250", emptyMap()),
                     SkipHttp.requests.single())
    }

    @Test fun `404 writes one known miss and a second request uses that entry`() = runBlocking {
        SkipHttp.reply(intro, 404, "not JSON")
        repeat(2) { assertTrue(SkipTimestampService.candidates("tvdb:101", null, null, 3600.0).isEmpty()) }
        assertEquals(1, count(intro))
        assertEquals(listOf("introdb:v4:tvdb_id=101:movie:3600000"), cache.writes.map { it.first })
        assertTrue(cache.writes.single().second.spans.isEmpty())
    }

    @Test fun `genuine empty media 200 is cacheable separately from response variants`() = runBlocking {
        SkipHttp.reply(intro, 200, """{"tvdb_id":101,"type":"movie"}""")
        repeat(2) { assertTrue(SkipTimestampService.candidates("tvdb:101", null, null, 3600.0).isEmpty()) }
        assertEquals(1, count(intro))
        assertEquals(1, cache.writes.size)
        assertTrue(cache.writes.single().second.spans.isEmpty())
    }

    @Test fun `variants invalid bodies transport and HTTP failures never write an IntroDB cache row`() = runBlocking {
        val cases = listOf(
            200 to """{"tvdb_id":101,"type":"tv","episodes":[]}""",
            200 to """{"tvdb_id":101,"type":"movie","versions":[]}""",
            200 to """{"tvdb_id":101,"type":"movie","versions":[],"intro":[]}""",
            200 to "not JSON",
            200 to ("""{"tvdb_id":101,"type":"movie"}""" + '\u0000' + "garbage"),
            200 to """{"tvdb_id":101,"type":"movie"}garbage""",
            0 to "", 400 to "rejected", 422 to "rejected", 429 to "throttled", 500 to "unavailable",
        )
        for ((status, body) in cases) {
            reset()
            SkipHttp.reply(intro, status, body)
            repeat(2) { assertTrue("status=$status", SkipTimestampService.candidates("tvdb:101", null, null, 3600.0).isEmpty()) }
            assertEquals("status=$status", 2, count(intro))
            assertTrue("status=$status", cache.writes.isEmpty())
            assertTrue("status=$status", cache.snapshot().isEmpty())
        }
    }

    @Test fun `legacy rows coexist with distinct release durations and movie versus specials entries`() = runBlocking {
        val legacy = SkipTimestampStore.Entry(System.currentTimeMillis(), listOf(StoredSpan("intro", 1000, 2000)))
        val preserved = mapOf("tvdb:101:0:0:3600" to legacy, "skipdb:tt1234567:0:0:3600" to legacy,
                              "vortx:tt1234567:0:0:3600" to legacy)
        preserved.forEach { (key, entry) -> cache.seed(key, entry) }
        SkipHttp.reply(intro, 200, media)
        SkipTimestampService.candidates("tvdb:101", null, null, 3600.1)
        SkipTimestampService.candidates("tvdb:101", null, null, 3600.2)
        SkipHttp.reply(intro, 200, """{"tvdb_id":101,"type":"tv","season":0,"episode":0}""")
        SkipTimestampService.candidates("tvdb:101", 0, 0, 3600.1)
        val expected = setOf("introdb:v4:tvdb_id=101:movie:3600100", "introdb:v4:tvdb_id=101:movie:3600200",
                             "introdb:v4:tvdb_id=101:tv:0:0:3600100")
        assertEquals(expected, cache.writes.map { it.first }.toSet())
        preserved.forEach { (key, entry) -> assertEquals(entry, cache.snapshot()[key]) }
        assertEquals(preserved.keys + expected, cache.snapshot().keys)
        assertEquals(3, count(intro))
    }

    private fun otherProviders() {
        SkipConfig.provider = "both"
        SkipConfig.communityKey = "synthetic-community-key"
        SkipConfig.customKey = "synthetic-custom-key"
        CustomSkipProvider.base = "https://mirror.example"
        CustomSkipProvider.hostname = "mirror.example"
        SkipHttp.reply(vortx, 200, """{"segments":{"intro":{"start_ms":10000,"end_ms":20000}}}""")
        SkipHttp.reply(community, 200, """{"segments":{"outro":{"start_ms":3400000,"end_ms":3500000}},"intro_length_estimate_ms":12345}""")
        SkipHttp.reply(custom, 200, """{"segments":{"preview":{"start_ms":3500000,"end_ms":3550000}}}""")
        AniSkipService.result = listOf(candidate(SkipSegment.Kind.RECAP, 0.0, 8.0, 0.92))
    }

    private val mirrorHash = "7cc0415210b60de6525a77b98f125543e08b38e6513a1bcd0ba866b275cb4f3d"

    @Test fun submissionWhileReadingCannotRestoreAnOldHitOrMiss() = runBlocking {
        for (status in listOf(200, 404)) {
            reset()
            SkipConfig.provider = "skipdb"
            CustomSkipProvider.base = "https://mirror.example"
            val keys = mapOf(
                vortx to "vortx:v2:tt1234567:1:2:3601700",
                community to "skipdb:v3:tt1234567:1:2:3601:3601700",
                custom to "customskip:v3:$mirrorHash:tt1234567:1:2:3601:3601700",
            )
            val body = """{"segments":{"intro":{"start_ms":0,"end_ms":12000}},"intro_length_estimate_ms":12000}"""
            for (address in keys.keys) SkipHttp.reply(address, status, body)
            SkipHttp.onRequest = { url -> cache.invalidate(keys.entries.single { url.startsWith(it.key) }.value) }
            assertTrue(SkipTimestampService.candidates("tt1234567", 1, 2, 3601.7).isEmpty())
            assertTrue(cache.writes.isEmpty())
            SkipHttp.onRequest = null
            val next = SkipTimestampService.candidates("tt1234567", 1, 2, 3601.7)
            assertEquals(if (status == 200) 3 else 0, next.size)
            assertTrue(keys.keys.all { count(it) == 2 })
        }
    }

    @Test fun exactCommunityHintNeverFetchesOrSubstitutesAnotherCutOrMirror() = runBlocking {
        SkipConfig.provider = "skipdb"
        CustomSkipProvider.base = "https://mirror.example"
        SkipHttp.reply(community, 200, """{"segments":{"recap":{"start_ms":0,"end_ms":15000},
            "intro":{"start_ms":15000,"end_ms":27000}},"intro_length_estimate_ms":12450}""")
        SkipHttp.reply(custom, 200, """{"segments":{},"intro_length_estimate_ms":28000}""")
        SkipTimestampService.candidates("tt1234567", 0, 2, 3600.073)
        assertEquals(1, count(community))
        assertEquals(1, count(custom))
        val requests = SkipHttp.requests.toList()
        cache.reads.clear()
        suspend fun hint(season: Int? = 0, episode: Int? = 2, duration: Long = 3600073L) =
            SkipTimestampService.cachedIntroEnd("tt1234567", season, episode, duration)
        assertEquals(27000, hint())
        assertEquals(listOf("skipdb:v3:tt1234567:0:2:3600:3600073"), cache.reads)
        SkipConfig.provider = "theintrodb"
        assertEquals(null, hint())
        SkipConfig.provider = "unknown"
        assertEquals(null, hint())
        assertEquals(1, cache.reads.size)
        SkipConfig.provider = "both"
        assertEquals(27000, hint())
        for (duration in listOf(0L, -1L, 3600074L, 3601000L, Int.MAX_VALUE + 1L)) assertEquals(null, hint(duration = duration))
        for (pair in listOf(null to 2, 0 to null, 1 to 2, 0 to 3, null to null)) {
            assertEquals(null, hint(pair.first, pair.second))
        }
        cache.invalidate("skipdb:v3:tt1234567:0:2:3600:3600073")
        assertEquals(null, hint())
        assertTrue(cache.reads.all { it.startsWith("skipdb:v3:") })
        assertEquals(requests, SkipHttp.requests)
    }

    @Test fun provingSeasonZeroOnlyCorrectsTheExistingCommunityRequest() = runBlocking {
        for (provider in listOf("both", "skipdb", "theintrodb")) {
            suspend fun requests(proven: Boolean): List<String> {
                reset()
                otherProviders()
                SkipConfig.provider = provider
                SkipHttp.reply(community, 200, """{"segments":{"intro":{"start_ms":7000,"end_ms":22100}}}""")
                SkipTimestampService.candidates("tt1234567", null, 2, 3600.073, confirmedSpecial = proven)
                assertEquals(0, count(intro))
                assertEquals(1, count(custom))
                assertEquals(1, count(vortx))
                assertEquals(if (provider == "theintrodb") 0 else 1, count(community))
                assertEquals(if (proven && provider != "theintrodb") 22100 else null,
                    SkipTimestampService.cachedIntroEnd("tt1234567", 0, 2, 3600073))
                return SkipHttp.requests.map { it.url }.sorted()
            }
            val before = requests(false)
            val after = requests(true)
            assertEquals(before.size, after.size)
            assertEquals(before.filterNot { it.startsWith(community) }, after.filterNot { it.startsWith(community) })
            if (provider != "theintrodb") {
                assertTrue(after.contains(community + "imdb_id=tt1234567&season=0&episode=2&duration=3600"))
            }
        }
    }

    @Test fun aMovieHintIsNeverUsedAsAnEpisodeOrAfterProviderRetirement() = runBlocking {
        SkipConfig.provider = "both"
        val movie = "skipdb:v3:tt1234567:none:none:90:90100"
        cache.seed(movie, SkipTimestampStore.Entry(System.currentTimeMillis(), emptyList(), 12345))
        suspend fun hint(season: Int? = null, episode: Int? = null) =
            SkipTimestampService.cachedIntroEnd("tt1234567", season, episode, 90100)
        assertEquals(null, hint()) // A season median alone is not a timestamp.
        val intro = StoredSpan("intro", 5000, 17000)
        val recorded = SkipTimestampStore.Entry(System.currentTimeMillis(), listOf(intro), 12345)
        for (bad in listOf(emptyList(), listOf(intro, intro), listOf(intro.copy(startMs = -1)),
                listOf(intro.copy(endMs = null)), listOf(intro.copy(endMs = 9999)),
                listOf(intro.copy(endMs = 90101)), listOf(intro.copy(kind = "credits")))) {
            cache.seed(movie, recorded.copy(spans = bad))
            assertEquals(null, hint())
        }
        cache.seed(movie, recorded)
        assertEquals(17000, hint())
        assertEquals(null, hint(null, 1))
        assertEquals(null, hint(0, null))
        assertEquals(null, hint(0, 1))
        cache.onRead = { SkipConfig.provider = "theintrodb" }
        assertEquals(null, hint())
        assertTrue(SkipHttp.requests.isEmpty())
    }

    @Test fun `different cuts are dropped and adjusted times and evidence survive a warm read`() = runBlocking {
        SkipConfig.provider = "skipdb"
        CustomSkipProvider.base = "https://mirror.example"
        CustomSkipProvider.hostname = "mirror.example"
        SkipHttp.reply(community, 200, """{"segments":{
            "intro":{"start_ms":1000,"end_ms":21000,"match":"exact","confidence":0.95},
            "recap":{"start_ms":-2000,"end_ms":16000,"match":"shifted","offset_ms":-4000,"adjusted":true,"confidence":0.42},
            "outro":{"start_ms":3000000,"end_ms":null,"match":"agnostic","confidence":0},
            "preview":{"start_ms":3200000,"end_ms":3300000,"match":"out-of-range","confidence":1}
        },"intro_length_estimate_ms":{"bad":true}}""")
        SkipHttp.reply(custom, 200, """{"segments":{
            "intro":{"start_ms":1000,"end_ms":49000,"match":"out-of-range"},
            "recap":{"start_ms":2000,"end_ms":39000,"confidence":0.22},
            "preview":{"start_ms":3300000,"end_ms":3350000}
        }}""")
        // Proxy responses use a different contract, even with similarly named fields.
        SkipHttp.reply(vortx, 200, """{"segments":{"intro":{"start_ms":0,"end_ms":20000,"match":"out-of-range","confidence":0}}}""")
        val expected = listOf(candidate(SkipSegment.Kind.INTRO, 0.0, 20.0, 0.95),
            candidate(SkipSegment.Kind.INTRO, 1.0, 21.0).copy(releaseMatched = true), candidate(SkipSegment.Kind.RECAP, -2.0, 16.0, 0.42),
            candidate(SkipSegment.Kind.CREDITS, 3000.0, 3600.0, 0.0), candidate(SkipSegment.Kind.RECAP, 2.0, 39.0, 0.22),
            candidate(SkipSegment.Kind.PREVIEW, 3300.0, 3350.0))
        repeat(2) { assertEquals(expected, SkipTimestampService.candidates("tt1234567", 1, 2, 3600.0)) }
        assertEquals(1, count(community))
        assertEquals(1, count(custom))
        assertEquals(null, cache.snapshot().getValue("skipdb:v3:tt1234567:1:2:3600:3600000").introEstimateMs)
    }

    @Test fun `malformed evidence is isolated and cannot create a negative cache entry`() = runBlocking {
        val invalid = listOf(
            "\"match\":null", "\"match\":0", "\"match\":true", "\"match\":{}", "\"match\":\"EXACT\"",
            "\"match\":\"new-cut\"", "\"confidence\":null", "\"confidence\":true", "\"confidence\":\"0.5\"",
            "\"confidence\":[]", "\"confidence\":-0.1", "\"confidence\":1.01", "\"confidence\":1e999",
            "\"confidence\":1.00000000000000001", "\"confidence\":-1e-999",
            "\"match\":\"out-of-range\",\"confidence\":false",
        )
        for (evidence in invalid) {
            reset()
            SkipConfig.provider = "skipdb"
            val bad = """{"start_ms":1200,"end_ms":30000,$evidence}"""
            SkipHttp.reply(community, 200, """{"segments":{"intro":$bad}}""")
            assertTrue(evidence, SkipTimestampService.candidates("tt1234567", null, null, 3600.0).isEmpty())
            assertTrue(evidence, cache.snapshot().isEmpty())
            SkipHttp.reply(community, 200, """{"segments":{"intro":$bad,"recap":{"start_ms":0,"end_ms":8000,"match":"exact"}}}""")
            repeat(2) {
                assertEquals(evidence, listOf(candidate(SkipSegment.Kind.RECAP, 0.0, 8.0).copy(releaseMatched = true)),
                    SkipTimestampService.candidates("tt1234567", null, null, 3600.0))
            }
            assertEquals(2, count(community))
        }
    }

    @Test fun `invalid direct payloads retry while genuine misses and excluded cuts cache`() = runBlocking {
        val tooDeep = "[".repeat(128) + "]".repeat(128)
        for (body in listOf("""{"segments":{"intro":false}}""", """{"segments":{"intro":{}}}""",
                """{"segments":{"intro":{"start_ms":"5","end_ms":9000}}}""",
                """{"segments":{"intro":{"start_ms":1,"end_ms":false}}}""",
                """{"segments":{"intro":{"start_ms":1,"start_ms":2}}}""",
                """{"segments":{},"extra":$tooDeep}""",
                """{"segments":{},"intro_length_estimate_ms":"bad"}""",
                """{"segments":{}}garbage""", """{"segments":null}""")) {
            reset()
            SkipConfig.provider = "skipdb"
            SkipHttp.reply(community, 200, body)
            repeat(2) { assertTrue(SkipTimestampService.candidates("tt1234567", 1, 2, 3800.0).isEmpty()) }
            assertEquals(body, 2, count(community))
            assertTrue(cache.snapshot().isEmpty())
        }
        for ((status, body) in listOf(404 to "", 200 to """{"segments":{}}""", 200 to """{"segments":{"intro":null}}""",
                200 to """{"segments":{"intro":{"start_ms":100,"match":"out-of-range","confidence":0.8}}}""")) {
            reset()
            SkipConfig.provider = "skipdb"
            SkipHttp.reply(community, status, body)
            repeat(2) { assertTrue(SkipTimestampService.candidates("tt1234567", 1, 2, 3800.0).isEmpty()) }
            assertEquals(1, count(community))
            assertTrue(cache.writes.single().second.spans.isEmpty())
        }
    }

    @Test fun mismatchedResponseCannotSeedTheCurrentEpisodeOrPreventACorrectedRead() = runBlocking {
        val wrong = listOf(
            """"imdb_id":"tt7654321","season":1,"episode":2""", """"imdb_id":null""",
            """"season":1,"episode":3""", """"season":2,"episode":2""",
            """"season":null,"episode":null""", """"season":1""", """"season":"1","episode":2""",
        )
        val segments = """"segments":{"intro":{"start_ms":1000,"end_ms":11000}}"""
        val expected = listOf(candidate(SkipSegment.Kind.INTRO, 1.0, 11.0))
        for ((index, echo) in wrong.withIndex()) {
            reset()
            SkipConfig.provider = "skipdb"
            val route = if (index % 2 == 0) community else {
                CustomSkipProvider.base = "https://mirror.example"
                custom
            }
            SkipHttp.reply(route, 200, "{$echo,$segments}")
            assertTrue(SkipTimestampService.candidates("tt1234567", 1, 2, 3600.0).isEmpty())
            assertTrue(cache.writes.isEmpty())
            SkipHttp.reply(route, 200, """{"imdb_id":"tt1234567","season":1,"episode":2,$segments}""")
            assertEquals(expected, SkipTimestampService.candidates("tt1234567", 1, 2, 3600.0))
            assertEquals(2, count(route))
        }
        reset()
        SkipConfig.provider = "skipdb"
        SkipHttp.reply(community, 200, """{"imdb_id":"tt1234567","season":null,"episode":null,$segments}""")
        assertEquals(expected, SkipTimestampService.candidates("tt1234567", null, null, 3600.0))
    }

    @Test fun cutChangesWithinOneWireSecondAreIsolatedOnEveryCachedProvider() = runBlocking {
        SkipConfig.provider = "skipdb"
        CustomSkipProvider.base = "https://mirror.example"
        for ((ms, end) in listOf(3600073 to 17000, 3600074 to 27000, 3600073 to 17000)) {
            for (provider in listOf(vortx, community, custom)) {
                SkipHttp.reply(provider, 200, """{"segments":{"intro":{"start_ms":1000,"end_ms":$end}}}""")
            }
            val result = SkipTimestampService.candidates("tt1234567", 1, 2, ms / 1000.0)
            assertEquals(List(3) { end / 1000.0 }, result.map { it.end })
            assertEquals(end, SkipTimestampService.cachedIntroEnd("tt1234567", 1, 2, ms.toLong()))
        }
        for (provider in listOf(vortx, community, custom)) assertEquals(2, count(provider))
        assertTrue(SkipHttp.requests.filter { it.url.startsWith(vortx) }.all { it.url == vortx + "key=imdb:tt1234567:1:2" })
        assertTrue(SkipHttp.requests.filterNot { it.url.startsWith(vortx) }.all { it.url.endsWith("&duration=3600") })
    }

    @Test fun `cache isolates milliseconds while the wire keeps whole seconds and distinct omitted fields`() = runBlocking {
        SkipConfig.provider = "skipdb"
        SkipHttp.reply(community, 200, """{"segments":{}}""")
        val stale = "skipdb:tt1234567:0:0:3600"
        cache.seed(stale, SkipTimestampStore.Entry(System.currentTimeMillis(), listOf(StoredSpan("intro", 0, 9000))))
        for (duration in listOf(3600.1, 3600.9, 3601.0, 0.0, -1.0, 0.5, 2147483647.75,
                Double.NaN, Double.NEGATIVE_INFINITY, Double.POSITIVE_INFINITY, 2147483648.0, Double.MAX_VALUE)) {
            assertTrue(SkipTimestampService.candidates("tt1234567", null, null, duration).isEmpty())
        }
        SkipTimestampService.candidates("tt1234567", 0, 0, 3600.0)
        val root = "skipdb:v3:tt1234567:"
        assertEquals(listOf("none:none:3600:3600100", "none:none:3600:3600900", "none:none:3601:3601000",
            "none:none:none:none", "none:none:0:500", "none:none:2147483647:2147483647750", "0:0:3600:3600000")
            .map { root + it }, cache.writes.map { it.first })
        assertEquals(listOf("&duration=3600", "&duration=3600", "&duration=3601", "", "&duration=0", "&duration=2147483647",
            "&season=0&episode=0&duration=3600").map { community + "imdb_id=tt1234567" + it },
            SkipHttp.requests.filter { it.url.startsWith(community) }.map { it.url })
    }

    @Test fun `custom mirrors partition paths and ports without exposing endpoint or media in logs`() = runBlocking {
        SkipConfig.provider = "skipdb"
        CustomSkipProvider.hostname = "mirror.example"
        SkipConfig.customKey = "fixture-auth"
        val legacy = "customskip:mirror.example:tt1234567:1:2:3600"
        cache.seed(legacy, SkipTimestampStore.Entry.miss())
        for ((index, base) in listOf("https://mirror.example","https://MIRROR.example:443",
                "https://mirror.example:443/private-path","https://mirror.example:8443/private-path").withIndex()) {
            CustomSkipProvider.base = base
            SkipHttp.reply("$base/api/segments?", 200, """{"segments":{"intro":{"start_ms":0,"end_ms":10000,"confidence":0.3}}}""")
            assertEquals(listOf(candidate(SkipSegment.Kind.INTRO, 0.0, 10.0, 0.3)),
                SkipTimestampService.candidates("tt1234567", 1, 2, 3600.0))
            assertEquals(if (index == 1) 0 else 1, count("$base/api/segments?"))
        }
        val keys = cache.writes.map { it.first }
        assertEquals(3, keys.distinct().size)
        assertEquals("customskip:v3:$mirrorHash:tt1234567:1:2:3600:3600000", keys.first())
        assertTrue(keys.all { it.matches(Regex("customskip:v3:[0-9a-f]{64}:tt1234567:1:2:3600:3600000")) })
        assertFalse(android.util.Log.messages.any { line ->
            listOf("mirror.example", "private-path", "fixture-auth", "tt1234567", "start_ms").any(line::contains)
        })
    }

    @Test fun `successful cached and failed lookups never log the requested title or private response`() = runBlocking {
        otherProviders()
        val marked = """{"segments":{"intro":{"start_ms":1000,"end_ms":11000}},"marker":"private-response-marker"}"""
        SkipHttp.reply(intro, 404)
        for (url in listOf(vortx, community, custom)) SkipHttp.reply(url, 200, marked)
        repeat(2) { assertEquals(4, SkipTimestampService.candidates("tt1234567", 1, 2, 3600.0).size) }
        for (url in listOf(vortx, intro, community, custom)) SkipHttp.reply(url, 503, "private-error-marker")
        assertEquals(AniSkipService.result, SkipTimestampService.candidates("tt1234567", 1, 3, 3600.0))
        val messages = android.util.Log.messages
        assertTrue(messages.any { it.contains("cache hit") })
        assertTrue(messages.any { it.contains("503") })
        for (marker in listOf("tt1234567", "imdb_id", "duration=", "mirror.example", "synthetic-custom-key",
                "synthetic-community-key", "private-response-marker", "start_ms", "private-error-marker")) {
            assertFalse(marker, messages.any { it.contains(marker) })
        }
    }

    @Test fun `both preserves VortX IntroDB SkipDB custom and AniSkip contributions in service order`() = runBlocking {
        otherProviders()
        SkipHttp.reply(intro, 200, """{"tvdb_id":101,"type":"tv","intro":[{"start_ms":30000,"end_ms":50000}]}""")
        val expected = listOf(candidate(SkipSegment.Kind.INTRO, 10.0, 20.0, 0.95),
            candidate(SkipSegment.Kind.INTRO, 30.0, 50.0), candidate(SkipSegment.Kind.CREDITS, 3400.0, 3500.0),
            candidate(SkipSegment.Kind.PREVIEW, 3500.0, 3550.0), candidate(SkipSegment.Kind.RECAP, 0.0, 8.0, 0.92))
        assertEquals(expected, SkipTimestampService.candidates("tt1234567", 1, 2, 3600.0))
        val expectedKeys = setOf("vortx:v2:tt1234567:1:2:3600000", "introdb:v4:imdb_id=tt1234567:tv:1:2:3600000",
                                 "skipdb:v3:tt1234567:1:2:3600:3600000", "customskip:v3:$mirrorHash:tt1234567:1:2:3600:3600000")
        assertEquals(expectedKeys, cache.snapshot().keys)
        assertEquals(12345, cache.snapshot().getValue("skipdb:v3:tt1234567:1:2:3600:3600000").introEstimateMs)
        assertEquals(mapOf("Authorization" to "Bearer synthetic-community-key"),
                     SkipHttp.requests.single { it.url.startsWith(community) }.headers)
        assertEquals(mapOf("Authorization" to "Bearer synthetic-custom-key"),
                     SkipHttp.requests.single { it.url.startsWith(custom) }.headers)
        assertEquals(AniSkipService.Call("tt1234567", 2, 3600.0), AniSkipService.calls.single())
        assertEquals(setOf(vortx + "key=imdb:tt1234567:1:2",
            intro + "imdb_id=tt1234567&season=1&episode=2&duration_ms=3600000",
            community + "imdb_id=tt1234567&season=1&episode=2&duration=3600",
            custom + "imdb_id=tt1234567&season=1&episode=2&duration=3600"), SkipHttp.requests.map { it.url }.toSet())
        assertTrue(SkipHttp.requests.all { it.method == "GET" })
        assertEquals(4, SkipHttp.requests.size)
    }

    @Test fun `non timestamp IntroDB result cannot suppress successful selected sibling providers`() = runBlocking {
        otherProviders()
        SkipHttp.reply(intro, 200, """{"tvdb_id":101,"type":"tv","episodes":[]}""")
        val expected = listOf(candidate(SkipSegment.Kind.INTRO, 10.0, 20.0, 0.95),
            candidate(SkipSegment.Kind.CREDITS, 3400.0, 3500.0), candidate(SkipSegment.Kind.PREVIEW, 3500.0, 3550.0),
            candidate(SkipSegment.Kind.RECAP, 0.0, 8.0, 0.92))
        repeat(2) { assertEquals(expected, SkipTimestampService.candidates("tt1234567", 1, 2, 3600.0)) }
        assertFalse(cache.snapshot().keys.any { it.startsWith("introdb:") })
        assertEquals(2, count(intro))
        assertEquals(1, count(vortx))
        assertEquals(1, count(community))
        assertEquals(1, count(custom))
        assertEquals(2, AniSkipService.calls.size)
    }

    @Test fun `skipdb selection omits IntroDB while unknown legacy value uses the IntroDB fallback`() = runBlocking {
        SkipConfig.provider = "skipdb"
        SkipHttp.reply(community, 200, """{"segments":{"intro":{"start_ms":20000,"end_ms":30000}}}""")
        assertEquals(listOf(candidate(SkipSegment.Kind.INTRO, 20.0, 30.0)),
                     SkipTimestampService.candidates("tt1234567", null, null, 3600.0))
        assertEquals(0, count(intro))
        assertEquals(1, count(community))
        reset()
        SkipConfig.provider = "legacy-unknown"
        SkipHttp.reply(intro, 200, media)
        assertEquals(2, SkipTimestampService.candidates("tvdb:101", null, null, 3600.0).size)
        assertEquals(1, count(intro))
        assertEquals(0, count(community))
    }

    @Test fun workerAndV4ProtectEveryStoryAcrossWarmReads() = runBlocking {
        SkipHttp.reply(vortx, 200, """{"segments":{"outro":{"start_ms":71000,"end_ms":100000},
            "post_credit":{"start_ms":92125,"end_ms":null}}}""")
        SkipHttp.reply(intro, 200, """{"tvdb_id":101,"type":"tv",
            "post_credit":[{"start_ms":80001,"end_ms":88000}],"credits":[{"start_ms":88000,"end_ms":100000}]}""")
        repeat(2) {
            val rows = SkipTimestampService.candidates("tt1234567", 1, 1, 100.0)
            assertEquals(listOf(80.001, 92.125), SegmentResolver.resolve(rows, 100.0).map { it.end })
        }
        assertEquals(1, count(vortx))
        assertEquals(1, count(intro))
    }
}
