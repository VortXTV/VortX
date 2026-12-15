package com.vortx.android.nzb

import com.vortx.android.diagnostics.DiagnosticsLog
import java.io.File
import java.net.URI
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * The indexer Test button on Android phone and TV, replayed against the shared fixture that the Apple checks
 * replay too (scripts/fixtures/nzb-indexer-test-v1.json): the real request builders, caps parser and
 * classification, with fixture answers through the test's transport seam. Nothing reaches a real indexer.
 */
class NzbIndexerClientCapsTest {
    private val fixture = JSONObject(fixtureFile().readText())
    private val bodies = fixture.getJSONObject("bodies")
    private val defaults = fixture.getJSONObject("defaults")

    @Test fun untrustedExtensionsAndContradictoryDeclarationsCannotEnableOverrides() {
        val xml = """<caps><extension><search available="yes" supportedParams="q"/></extension>
            <searching xmlns:other="https://example.invalid"><other:tv-search available="yes" supportedParams="imdbid,season,ep"/>
            <movie-search available="no"/><movie-search available="yes" supportedParams="imdbid"/>
            </searching></caps>"""
        val caps = NzbIndexerClient().parseCaps(xml.toByteArray()) as NzbIndexerClient.CapsResponse.Caps
        assertEquals(NzbSearchSupport(), caps.capabilities.support)
    }

    @Test fun testDoesNotSendAfterTheSavedRevisionChanges() = runBlocking {
        var requests = 0
        val test = NzbIndexerConnectionTest(transport = { _, _ ->
            requests++
            NzbTestReply.Http(200, bodies.getString("capsBoth").toByteArray())
        })
        repeat(2) {
            val report = test.run("https://indexer.example/api", "fixture") { requests == 0 }
            assertEquals(NzbIndexerTestOutcome.ProfileChanged, report.outcome)
        }
        assertEquals(1, requests)
    }

    @Test fun everyFixtureScenarioReachesTheSameOutcomeAsApple() = runBlocking {
        val scenarios = fixture.getJSONArray("scenarios")
        for (index in 0 until scenarios.length()) {
            val scenario = scenarios.getJSONObject(index)
            val name = scenario.getString("name")
            val replies = ArrayDeque(scenario.getJSONArray("replies").objects().map(::reply))
            val urls = mutableListOf<URI>()
            val test = NzbIndexerConnectionTest(transport = { url, _ ->
                urls += url
                replies.removeFirstOrNull() ?: NzbTestReply.Failed(NzbTestFailure.UNREACHABLE)
            })
            val report = test.run(
                scenario.optString("endpoint", defaults.getString("endpoint")),
                scenario.optString("apiKey", defaults.getString("apiKey")),
            )
            val expectedRequests = scenario.getJSONArray("requests").strings()
            assertEquals("$name: requests", expectedRequests, urls.map { it.param("t") })
            // Every request carries the key, trimmed: a key pasted with spaces around it still works.
            val sentKey = scenario.optString("sentKey", defaults.getString("apiKey"))
            assertTrue("$name: sends the key $sentKey as typed, trimmed", urls.all { it.param("apikey") == sentKey })
            assertEquals("$name: report lists its requests", expectedRequests, report.requests.map { it.wire })
            assertEquals("$name: outcome", scenario.getString("outcome"), report.outcome.key)
            assertEquals("$name: refusal code", scenario.optInteger("code"), report.outcome.code)
            assertEquals("$name: HTTP status", scenario.optInteger("status"), report.outcome.status)
            assertEquals("$name: capabilities", scenario.takeIf { it.has("capabilities") }?.getString("capabilities"), report.outcome.capabilities?.key)
            assertEquals("$name: time taken only when a request was made", urls.isEmpty(), report.elapsedMs == null)
        }
    }

    @Test fun aPressOfTestSendsTheKeyTheSharedRuleAllows() {
        val section = fixture.getJSONObject("keyChoices")
        val savedKey = section.getString("savedKey")
        for (item in section.getJSONArray("cases").objects()) {
            val name = item.getString("name")
            val readable = item.optBoolean("savedKeyReadable", true)
            var reads = 0
            val start = NzbIndexerConnectionTest.start(
                profileCurrent = item.optBoolean("profileCurrent", true),
                endpoint = item.getString("endpoint"),
                typedKey = item.optString("typedKey", ""),
                savedEndpoint = if (item.isNull("saved")) null else item.getString("saved"),
            ) { reads++; savedKey.takeIf { readable } }
            if (item.has("send")) {
                assertEquals("$name: sends", NzbTestStart.Send(item.getString("send")), start)
            } else {
                assertEquals("$name: shows", item.getString("outcome"), (start as? NzbTestStart.Settle)?.outcome?.key)
            }
            // The saved key is read only when it is about to be sent (or turns out unreadable), never otherwise.
            val expectedReads = if (item.optString("send") == savedKey || !readable) 1 else 0
            assertEquals("$name: saved key reads", expectedReads, reads)
        }
    }

    @Test fun capsAndTheKeyCheckAskForTheRightThings() {
        val client = NzbIndexerClient()
        val endpoint = URI("https://indexer.example/newznab/api")
        val caps = client.capsRequest(endpoint, "a&b=c key")
        val search = client.testSearchRequest(endpoint, "a&b=c key")
        assertEquals("indexer.example", caps.host)
        assertEquals("/newznab/api", caps.path)
        assertEquals("caps", caps.param("t"))
        assertEquals("xml", caps.param("o"))
        assertEquals("a&b=c key", caps.param("apikey"))
        assertTrue(caps.rawQuery.contains("apikey=a%26b%3Dc%20key"))
        assertEquals("search", search.param("t"))
        assertEquals("1", search.param("limit"))
        assertNull("the key check sends no query text", search.param("q"))
        assertEquals("/api", client.capsRequest(URI("https://drunkenslug.example"), "key").path)
        assertTrue(runCatching { client.capsRequest(endpoint, " ") }.isFailure)
        assertTrue(runCatching { client.capsRequest(URI("http://indexer.example/api"), "key") }.isFailure)
    }

    @Test fun capsParserReadsSearchesAndRefusesEverythingElse() {
        val client = NzbIndexerClient()
        fun caps(name: String) = client.parseCaps(bodies.getString(name).toByteArray())
        assertEquals(NzbIndexerClient.CapsResponse.Caps(NzbIndexerCapabilities(true, true,
            NzbSearchSupport(title = true, movieId = true))), caps("capsBoth"))
        assertEquals(NzbIndexerClient.CapsResponse.Caps(NzbIndexerCapabilities(true, false)), caps("capsMovieOnly"))
        assertEquals(NzbIndexerClient.CapsResponse.Caps(NzbIndexerCapabilities(false, false)), caps("capsBare"))
        assertEquals(NzbIndexerClient.CapsResponse.Error(100), caps("error100"))
        for (name in listOf("html", "capsEntityBomb", "rssOne", "empty")) {
            assertTrue("caps refuses $name", runCatching { caps(name) }.exceptionOrNull() is NzbFailure.Malformed)
        }
        assertTrue(runCatching { client.parseCaps("<error/>".toByteArray()) }.exceptionOrNull() is NzbFailure.Malformed)
        val oversized = ByteArray(NzbIndexerClient.MAX_RESPONSE_BYTES + 1) { ' '.code.toByte() }
        assertTrue(runCatching { client.parseCaps(oversized) }.isFailure)
    }

    @Test fun timeTakenReadsLikeApple() {
        val durations = fixture.getJSONArray("durations")
        for (index in 0 until durations.length()) {
            val pair = durations.getJSONArray(index)
            assertEquals("${pair.getLong(0)} ms", pair.getString(1), nzbTestSeconds(pair.getLong(0)))
        }
    }

    @Test fun oneTimeBudgetCoversBothRequests() = runBlocking {
        var now = 0L
        val urls = mutableListOf<URI>()
        val test = NzbIndexerConnectionTest(
            transport = { url, _ -> urls += url; now += 25_000; NzbTestReply.Http(503, ByteArray(0)) },
            clock = { now },
        )
        val report = test.run("https://indexer.example/api", "key")
        assertEquals("timedOut", report.outcome.key)
        assertEquals("the search is never sent once the budget is spent", 1, urls.size)
        assertEquals(25_000L, report.elapsedMs)
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun closingTheEditorCancelsTheTest() = runTest {
        val urls = mutableListOf<URI>()
        val test = NzbIndexerConnectionTest(transport = { url, _ ->
            urls += url
            delay(5_000)
            NzbTestReply.Http(200, bodies.getString("capsBoth").toByteArray())
        })
        val running = async { test.run("https://indexer.example/api", "key") }
        advanceTimeBy(100)
        running.cancel()
        try {
            running.await()
            fail("a cancelled test reports nothing")
        } catch (_: CancellationException) {
        }
        assertEquals("a cancelled test sends no further request", 1, urls.size)
    }

    @Test fun diagnosticsNameTheHostAndResultButNeverTheKey() = runBlocking {
        val lines = mutableListOf<String>()
        DiagnosticsLog.linesForTest = lines
        try {
            val replies = ArrayDeque(listOf(
                NzbTestReply.Http(200, bodies.getString("capsBoth").toByteArray()),
                NzbTestReply.Http(200, bodies.getString("rssOne").toByteArray()),
            ))
            val test = NzbIndexerConnectionTest(transport = { _, _ -> replies.removeFirst() })
            test.run("https://indexer.example/api", "super-secret-key-123")
        } finally {
            DiagnosticsLog.linesForTest = null
        }
        assertEquals(1, lines.size)
        assertTrue(lines.single(), lines.single().startsWith("usenet indexer test host=indexer.example result=working requests=caps,search"))
        assertFalse(lines.single().contains("super-secret-key-123"))
        assertFalse(lines.single().contains("apikey"))
    }

    private fun reply(raw: JSONObject): NzbTestReply = if (raw.has("failure")) {
        NzbTestReply.Failed(NzbTestFailure.entries.single { it.wire == raw.getString("failure") })
    } else {
        NzbTestReply.Http(raw.getInt("status"), bodies.getString(raw.getString("body")).toByteArray())
    }

    private fun URI.param(name: String): String? = rawQuery.orEmpty().split('&')
        .map { it.substringBefore('=') to java.net.URLDecoder.decode(it.substringAfter('=', ""), "UTF-8") }
        .firstOrNull { it.first == name }?.second

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map(::getJSONObject)
    private fun JSONArray.strings(): List<String> = (0 until length()).map(::getString)
    private fun JSONObject.optInteger(key: String): Int? = if (has(key) && !isNull(key)) getInt(key) else null

    companion object {
        /** The shared fixture lives at the repository root; Gradle runs unit tests from the module directory. */
        fun fixtureFile(): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/fixtures/nzb-indexer-test-v1.json") }
                .firstOrNull(File::isFile) ?: error("The shared indexer test fixture is unavailable")
        }
    }
}
