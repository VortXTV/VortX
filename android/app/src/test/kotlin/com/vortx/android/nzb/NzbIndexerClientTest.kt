package com.vortx.android.nzb

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.json.JSONObject
import java.net.URI
import java.util.Locale

class NzbIndexerClientTest {
    private val config = NzbIndexerConfig(id = "alpha", name = "Indexer", endpoint = "https://indexer.example/api")
    private val episode = NzbSearch(title = "Example Show", seriesImdbId = "tt1234567", season = 2, episode = 3)

    @Test fun bothSearchesAndResultMatchingUseAsciiEvenInArabicLocales() = runBlocking {
        val original = Locale.getDefault(Locale.Category.FORMAT)
        try {
            Locale.setDefault(Locale.Category.FORMAT, Locale.forLanguageTag("ar-EG"))
            val calls = mutableListOf<URI>()
            val client = NzbIndexerClient { url, _ ->
                calls += url
                val xml = """<rss><channel><item><title>Example.S02E03</title><enclosure url="https://indexer.example/shared"/></item></channel></rss>"""
                NzbHttpResponse(200, xml.toByteArray())
            }
            val both = config.copy(searchPlan = NzbSearchPlan(NzbSearchMode.BOTH, NzbSearchSupport(title = true, episodeId = true)))
            val rows = client.search(both, "fixture", episode).getOrThrow()
            assertTrue("season=S02" in calls[0].query)
            assertTrue("S02E03" in calls[1].query)
            assertEquals("Example.S02E03", rows.single().title)
        } finally {
            Locale.setDefault(Locale.Category.FORMAT, original)
        }
    }

    @Test fun wrongEpisodeCannotShadowTheValidTitleResultAtTheSameUrl() = runBlocking {
        val client = NzbIndexerClient { url, _ ->
            val name = if ("t=search" in url.query) "Correct.S02E03" else "Wrong.S02E04"
            val xml = """<rss><channel><item><title>$name</title><enclosure url="https://indexer.example/shared"/></item></channel></rss>"""
            NzbHttpResponse(200, xml.toByteArray())
        }
        val both = config.copy(searchPlan = NzbSearchPlan(NzbSearchMode.BOTH, NzbSearchSupport(title = true, episodeId = true)))
        assertEquals(listOf("Correct.S02E03"), client.search(both, "fixture", episode).getOrThrow().map { it.title })
    }

    @Test fun modesAreScopedToTheTestedCapabilitiesAndSavedIndexer() = runBlocking {
        val calls = mutableListOf<URI>()
        val client = NzbIndexerClient { url, _ ->
            calls += url
            val title = if ("t=search" in url.query) "Extra" else "First"
            val xml = """<rss><channel>
                <item><title>Shared.S02E03</title><enclosure url="https://indexer.example/shared"/></item>
                <item><title>$title.S02E03</title><enclosure url="https://indexer.example/$title"/></item>
                <item><title>Wrong.S02E04</title><enclosure url="https://indexer.example/wrong"/></item>
                </channel></rss>"""
            NzbHttpResponse(200, xml.toByteArray())
        }
        val xml = """<caps><searching><search available="yes" supportedParams="q"/>
            <movie-search available="no" supportedParams="imdbid"/>
            <tv-search available="yes" supportedParams=" IMDbID, Season, EP "/></searching></caps>"""
        val support = (client.parseCaps(xml.toByteArray()) as NzbIndexerClient.CapsResponse.Caps).capabilities.support
        assertEquals(NzbSearchSupport(title = true, episodeId = true), support)
        val both = config.copy(searchPlan = NzbSearchPlan(NzbSearchMode.BOTH, support))
        val id = config.copy(id = "second", searchPlan = NzbSearchPlan(NzbSearchMode.ID, support))
        val title = config.copy(searchPlan = NzbSearchPlan(NzbSearchMode.TITLE, support))
        assertEquals(listOf("Shared.S02E03", "First.S02E03", "Extra.S02E03"),
            client.search(both, "fixture", episode).getOrThrow().map { it.title })
        assertEquals(2, calls.size)
        assertTrue("imdbid=1234567" in calls[0].query && "q=" !in calls[0].query && "season=S02" in calls[0].query)
        assertTrue("t=search" in calls[1].query && "S02E03" in calls[1].query && "imdbid" !in calls[1].query)
        calls.clear()
        client.search(id, "fixture", episode.copy(seriesImdbId = null)).getOrThrow()
        client.search(id, "fixture", NzbSearch("Movie", movieImdbId = "tt321")).getOrThrow()
        assertTrue(calls.isEmpty())
        client.search(title, "fixture", episode).getOrThrow()
        client.search(both, "fixture", NzbSearch("Movie", movieImdbId = "tt321")).getOrThrow()
        assertEquals(2, calls.size)
        assertTrue(calls.all { "t=search" in it.query && "imdbid" !in it.query })
        calls.clear()
        client.search(config, "fixture", episode).getOrThrow()
        assertTrue("q=" in calls.single().query && "imdbid=1234567" in calls.single().query)
        assertEquals(null, decodeNzbSearchPlan(JSONObject()))
        assertEquals(id.searchPlan, decodeNzbSearchPlan(JSONObject().put("searchPlan", id.searchPlan!!.toJson())))
        assertTrue(runCatching { decodeNzbSearchPlan(JSONObject("""{"searchPlan":{"mode":"future"}}""")) }.isFailure)
    }

    @Test fun combinedSearchDoesNotRetryARefusalOrDropAValidFirstAnswer() = runBlocking {
        val both = config.copy(searchPlan = NzbSearchPlan(NzbSearchMode.BOTH, NzbSearchSupport(true, true, true)))
        var calls = 0
        val refusal = NzbIndexerClient { _, _ -> calls++; NzbHttpResponse(200, "<error code='100'/>".toByteArray()) }
        assertTrue(refusal.search(both, "fixture", episode).isFailure)
        assertEquals(1, calls)
        val partial = NzbIndexerClient { _, _ ->
            calls++
            if (calls == 3) throw NzbFailure.Transport
            NzbHttpResponse(200, """<rss><channel><item><title>First.S02E03</title><enclosure url="https://indexer.example/1"/></item></channel></rss>""".toByteArray())
        }
        assertEquals("First.S02E03", partial.search(both, "fixture", episode).getOrThrow().single().title)
        assertEquals(3, calls)
    }

    @Test fun typedTvRequestUsesNewznabFieldsAndNeverLeaksEndpointQuery() {
        val url = NzbIndexerClient().request(URI(config.endpoint), "secret key", episode, fallback = false)
        assertTrue(url.query!!.contains("t=tvsearch"))
        assertTrue(url.query!!.contains("imdbid=1234567"))
        assertTrue(url.query!!.contains("season=S02"))
        assertTrue(url.query!!.contains("ep=3"))
        assertTrue(url.rawQuery!!.contains("apikey=secret%20key"))
        assertTrue(NzbIndexerEndpointPolicy.validate("https://indexer.example/api?apikey=leak").isFailure)
        assertTrue(NzbIndexerEndpointPolicy.validate("https://user:pass@indexer.example/api").isFailure)
        assertTrue(NzbIndexerEndpointPolicy.validate("http://indexer.example/api").isFailure)
    }

    @Test fun siteAddressesResolveToTheirNewznabApi() {
        mapOf(
            "drunkenslug.com" to "https://drunkenslug.com/api",
            "https://ninjacentral.co.za" to "https://ninjacentral.co.za/api",
            "https://ninjacentral.co.za/" to "https://ninjacentral.co.za/api",
            "https://api.nzbgeek.info/api" to "https://api.nzbgeek.info/api",
            "https://indexer.example/newznab/api" to "https://indexer.example/newznab/api",
        ).forEach { (typed, expected) ->
            assertEquals(typed, expected, NzbIndexerEndpointPolicy.validate(typed).getOrThrow().toString())
        }
        assertTrue(NzbIndexerEndpointPolicy.validate("http://drunkenslug.com").isFailure)
        val episode = NzbSearch(title = "Show", season = 2, episode = 3)
        val url = NzbIndexerClient().request(URI("https://drunkenslug.com"), "key", episode, fallback = false)
        assertEquals("/api", url.path)
    }

    @Test fun parserRejectsDtdAndRetainsOnlySafeRows() {
        val client = NzbIndexerClient()
        val safe = """<rss><channel><item><title>Good</title><enclosure url="https://indexer.example/get?r=token" length="42"/></item><item><title>Bad</title><enclosure url="http://bad.example/get"/></item></channel></rss>""".toByteArray()
        val parsed = client.parse(safe) as NzbIndexerClient.Response.Releases
        assertEquals(1, parsed.releases.size)
        assertEquals("Good", parsed.releases.single().title)
        assertTrue(runCatching { client.parse("<!DOCTYPE rss [<!ENTITY x 'boom'>]><rss/>".toByteArray()) }.exceptionOrNull() is NzbFailure.Malformed)
    }

    @Test fun genericFallbackRunsOnlyForNewznab203() = runBlocking {
        val requests = mutableListOf<URI>()
        val client = NzbIndexerClient { url, _ ->
            requests += url
            if (requests.size == 1) NzbHttpResponse(200, "<error code=\"203\"/>".toByteArray())
            else NzbHttpResponse(200, "<rss><channel><item><title>Example.Show.S02E03</title><enclosure url=\"https://indexer.example/get?r=x\"/></item></channel></rss>".toByteArray())
        }
        assertEquals(1, client.search(config, "key", episode).getOrThrow().size)
        assertEquals(2, requests.size)
        assertTrue(requests.last().query!!.contains("t=search"))

        val noFallback = NzbIndexerClient { url, _ -> requests += url; NzbHttpResponse(200, "<error code=\"201\"/>".toByteArray()) }
        assertFalse(noFallback.search(config, "key", episode).isSuccess)
        assertEquals(3, requests.size)
    }
}
