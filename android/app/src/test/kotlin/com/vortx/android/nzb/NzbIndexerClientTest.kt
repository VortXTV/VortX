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

    private fun rss(vararg titles: String): String {
        val items = titles.mapIndexed { index, title ->
            "<item><title>$title</title><enclosure url='https://indexer.example/$index'/></item>"
        }
        return "<rss><channel>${items.joinToString("")}</channel></rss>"
    }

    @Test fun conflictingEpisodesAllowOneStrictTitleFallback() = runBlocking {
        val actions = mutableListOf<String>()
        val client = NzbIndexerClient { url, _ ->
            val primary = "t=tvsearch" in url.query
            actions += if (primary) "tvsearch" else "search"
            val body = if (primary) rss("Other.S02E04", "Other.S02E030", "Other.2x05", "Other.Season 3.Complete",
                "Example.Season 2 Episode 4", "Example.S02E04-E06", "Example.S02E02E04", "Example.E04",
                "Example.2x4", "Example.S02E01-720.WEB", "Example.S02E02.S02E04", "Other.S03-S05.Complete")
            else rss("Example.S02E03", "Other.S02E030", "Example.S02.Pack", "Unmarked", "Other.2x3D",
                "Example.S01-S03.Complete", "Other.S02E01-720.WEB", "Other.S02E02.S02E04", "Example.S02E02-S02E04")
            NzbHttpResponse(200, body.toByteArray())
        }
        val result = client.search(config, "fixture", episode).getOrThrow()
        assertEquals(listOf("tvsearch", "search"), actions)
        assertEquals(listOf("Example.S02E03", "Example.S02E02-S02E04"), result.map { it.title })
        actions.clear()
        val restricted = config.copy(searchPlan = NzbSearchPlan(NzbSearchMode.AUTO, NzbSearchSupport(episodeId = true)))
        assertTrue(client.search(restricted, "fixture", episode).getOrThrow().isEmpty())
        assertEquals(listOf("tvsearch"), actions)
        var calls = 0
        val unsupported = NzbIndexerClient { _, _ ->
            calls++
            NzbHttpResponse(200, "<error code='203'/>".toByteArray())
        }
        assertTrue(unsupported.search(restricted, "fixture", episode).isFailure)
        assertEquals(1, calls)
    }

    @Test fun typedEpisodeKeepsMatchingSeasonAndUnknownWithoutConflictingCoordinates() = runBlocking {
        var calls = 0
        val keep = listOf("Example.S02E03", "Example.2x03", "Example.S02.Complete", "Example.1920x1080",
            "Example.2x4K.WEB", "Example.2x720p",
            "Example.Season 2 Episode 3", "Example.S02E02-E04", "Example.S02E01E03", "Example.S02E01-04",
            "Example.S02-S03.Complete", "Example.S01-S03.Complete", "Example.2x3", "Example.S02E02-S02E04")
        val client = NzbIndexerClient { _, _ ->
            calls++
            val body = rss("Other.S02E04", "Other.S03.Pack", *keep.toTypedArray())
            NzbHttpResponse(200, body.toByteArray())
        }
        assertEquals(keep, client.search(config, "fixture", episode).getOrThrow().map { it.title })
        assertEquals(1, calls)
    }

    @Test fun conflictingRowsCanSpendOnlyTheUnusedPrimaryBudget() = runBlocking {
        var now = 0L
        val limits = mutableListOf<Int>()
        val client = NzbIndexerClient(clock = { now }) { _, timeout ->
            limits += timeout
            now += if (limits.size == 1) 14_880L else 50L
            NzbHttpResponse(200, rss(if (limits.size == 1) "Other.S02E05" else "Example.S02E03").toByteArray())
        }
        assertEquals("Example.S02E03", client.search(config, "fixture", episode).getOrThrow().single().title)
        assertEquals(listOf(15_000, 120), limits)
    }

    @Test fun noDispatchOrAcceptanceAfterTheConflictBudgetExpires() = runBlocking {
        for (elapsed in listOf(15_000L, 14_999L)) {
            var now = 0L
            var calls = 0
            val client = NzbIndexerClient(clock = { now }) { _, _ ->
                calls++
                now += if (calls == 1) elapsed else 2L
                NzbHttpResponse(200, rss(if (calls == 1) "Other.S02E04" else "Example.S02E03").toByteArray())
            }
            assertTrue(client.search(config, "fixture", episode).isFailure)
            assertEquals(if (elapsed == 15_000L) 1 else 2, calls)
        }
    }

    @Test fun withdrawalAfterConflictingRowsStopsTheTitleFallback() = runBlocking {
        var calls = 0
        val client = NzbIndexerClient { _, _ ->
            calls++
            NzbHttpResponse(200, rss("Other.S02E04").toByteArray())
        }
        assertTrue(client.search(config, "fixture", episode) { calls == 0 }.isFailure)
        assertEquals(1, calls)
    }

    @Test fun refusalMalformedOrUnusableRowsNeverAuthoriseASecondSearch() = runBlocking {
        val unlinked = "<rss><channel><item><title>Other.S02E04</title></item></channel></rss>"
        val mixedError = rss("Other.S02E04").replace("</channel>",
            "<newznab:error xmlns:newznab='urn:test' code='100'/></channel>")
        for (body in listOf(mixedError, "<error code='100'/>", "<error code='0203'/>", "<rss><channel/>",
            "<rss><channel><error code='203'/></channel></rss>", unlinked, "<rss><")) {
            var calls = 0
            val client = NzbIndexerClient { _, _ ->
                calls++
                NzbHttpResponse(200, body.toByteArray())
            }
            assertTrue(client.search(config, "fixture", episode).getOrNull().isNullOrEmpty())
            assertEquals(1, calls)
        }
    }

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
