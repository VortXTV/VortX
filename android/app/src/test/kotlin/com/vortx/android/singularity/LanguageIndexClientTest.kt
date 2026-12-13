package com.vortx.android.singularity

import java.util.Locale
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * The Android language index client: the read and the contribution Apple's `LanguageIndexClient.swift` makes to
 * `subtitles.vortx.tv/lang`, signed the same way, plus the pure chip merge both detail screens show. Every reply
 * here is a fixture (`src/test/resources/language-index`); nothing leaves the test.
 */
class LanguageIndexClientTest {
    private val base = "https://subtitles.vortx.tv"
    private val key = "imdb:tt0111161"
    private val open = LanguageIndexClient.Gates(enabled = true, contribute = true, consented = true, minSeen = 1)

    private class FakeHttp(
        private val reply: suspend (LanguageIndexClient.Request) -> LanguageIndexClient.Response?,
    ) : LanguageIndexClient.Http {
        val requests = mutableListOf<LanguageIndexClient.Request>()
        override suspend fun send(request: LanguageIndexClient.Request): LanguageIndexClient.Response? {
            requests += request
            return reply(request)
        }
    }

    private fun fixture(name: String): String =
        requireNotNull(javaClass.getResource("/language-index/$name")) { "missing fixture $name" }.readText()

    private fun replying(status: Int, fixtureName: String? = null) =
        FakeHttp { LanguageIndexClient.Response(status, fixtureName?.let(::fixture)) }

    /** The observe-mode signature the edge expects: HMAC-SHA256 with the empty key over METHOD, path and time. */
    private fun emptyKeySignature(message: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(ByteArray(64), "HmacSHA256"))
        return mac.doFinal(message.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
    }

    // ---------------------------------------------------------------- read

    @Test fun `the read is one signed GET of the title's key`() = runTest {
        val http = replying(200, "lang-response-ok.json")
        LanguageIndexClient.fetch(key, open, base, http)

        val request = http.requests.single()
        assertEquals("GET", request.method)
        assertEquals("https://subtitles.vortx.tv/lang/imdb:tt0111161", request.url)
        assertEquals("application/json", request.headers["accept"])
        assertNull(request.body)
        val ts = requireNotNull(request.headers["X-VX-Ts"]) { "the read is signed" }
        assertEquals("k1", request.headers["X-VX-Kid"])
        assertEquals(emptyKeySignature("GET\n/lang/imdb:tt0111161\n$ts"), request.headers["X-VX-Sig"])
    }

    @Test fun `a good reply becomes the title's availability`() = runTest {
        val availability = LanguageIndexClient.fetch(key, open, base, replying(200, "lang-response-ok.json"))

        assertNotNull(availability)
        assertEquals(42, availability!!.seenCount)
        assertEquals(mapOf("en" to 12, "ko" to 30, "eng" to 2, "pt-br" to 3), availability.audioLangs)
        assertEquals(mapOf("en" to 40, "fr" to 5, "es" to 1), availability.subLangs)
    }

    @Test fun `too little community signal reads as no answer`() = runTest {
        val strict = open.copy(minSeen = 3)
        assertNull(LanguageIndexClient.fetch(key, strict, base, replying(200, "lang-response-below-floor.json")))
        assertNotNull(LanguageIndexClient.fetch(key, open, base, replying(200, "lang-response-below-floor.json")))
    }

    @Test fun `entries that are not a language count are skipped, the rest is kept`() = runTest {
        val availability = LanguageIndexClient.fetch(key, open, base, replying(200, "lang-response-junk-entries.json"))

        assertEquals(mapOf("en" to 3), availability?.audioLangs)
        assertEquals(mapOf("fr" to 1), availability?.subLangs)
    }

    @Test fun `a reply in the wrong shape, an error status or no reply reads as no answer`() = runTest {
        assertNull(LanguageIndexClient.fetch(key, open, base, replying(200, "lang-response-wrong-shape.json")))
        assertNull(LanguageIndexClient.fetch(key, open, base, FakeHttp { LanguageIndexClient.Response(200, "not json") }))
        assertNull(LanguageIndexClient.fetch(key, open, base, replying(503, "lang-response-ok.json")))
        assertNull(LanguageIndexClient.fetch(key, open, base, FakeHttp { null }))
        assertNull(LanguageIndexClient.fetch(key, open, base, FakeHttp { error("socket closed") }))
    }

    @Test fun `with the feature off or the community switch off nothing is asked`() = runTest {
        val http = replying(200, "lang-response-ok.json")
        assertNull(LanguageIndexClient.fetch(key, open.copy(enabled = false), base, http))
        assertNull(LanguageIndexClient.fetch(key, open.copy(consented = false), base, http))
        assertTrue(http.requests.isEmpty())
    }

    // ---------------------------------------------------------------- contribute

    @Test fun `a contribution is one signed POST of codes only`() = runTest {
        val http = replying(204)
        val ledger = LanguageIndexClient.ContributionLedger()
        val sent = LanguageIndexClient.contribute(
            key, listOf("ENG", "ko", " en "), listOf("fre", ""), "name", open, base, http, ledger,
        )

        assertTrue(sent)
        val request = http.requests.single()
        assertEquals("POST", request.method)
        assertEquals("https://subtitles.vortx.tv/lang/contribute", request.url)
        assertEquals("application/json", request.headers["content-type"])
        val ts = requireNotNull(request.headers["X-VX-Ts"]) { "the contribution is signed" }
        assertEquals("k1", request.headers["X-VX-Kid"])
        assertEquals(emptyKeySignature("POST\n/lang/contribute\n$ts"), request.headers["X-VX-Sig"])
        val body = JSONObject(requireNotNull(request.body))
        assertEquals(setOf("content_key", "audioLangs", "subLangs", "provenance"), body.keys().asSequence().toSet())
        assertEquals(key, body.getString("content_key"))
        assertEquals(listOf("en", "ko"), body.getJSONArray("audioLangs").strings())
        assertEquals(listOf("fr"), body.getJSONArray("subLangs").strings())
        assertEquals("name", body.getString("provenance"))
    }

    @Test fun `each code is told once per title, a failed send is tried again`() = runTest {
        val ledger = LanguageIndexClient.ContributionLedger()
        val ok = replying(204)
        assertTrue(LanguageIndexClient.contribute(key, listOf("en"), emptyList(), "name", open, base, ok, ledger))
        assertFalse(LanguageIndexClient.contribute(key, listOf("en"), emptyList(), "name", open, base, ok, ledger))
        assertTrue(LanguageIndexClient.contribute(key, listOf("en", "ko"), listOf("en"), "name", open, base, ok, ledger))
        val second = JSONObject(requireNotNull(ok.requests.last().body))
        assertEquals(listOf("ko"), second.getJSONArray("audioLangs").strings())
        assertEquals(listOf("en"), second.getJSONArray("subLangs").strings())
        assertEquals(2, ok.requests.size)

        val failing = replying(500)
        assertFalse(LanguageIndexClient.contribute(key, listOf("fr"), emptyList(), "name", open, base, failing, ledger))
        assertTrue(LanguageIndexClient.contribute(key, listOf("fr"), emptyList(), "name", open, base, ok, ledger))
        assertEquals(listOf("fr"), JSONObject(requireNotNull(ok.requests.last().body)).getJSONArray("audioLangs").strings())

        // No reply at all is a send that did not land, so it is tried again too.
        assertFalse(LanguageIndexClient.contribute(key, listOf("de"), emptyList(), "name", open, base, FakeHttp { null }, ledger))
        assertTrue(LanguageIndexClient.contribute(key, listOf("de"), emptyList(), "name", open, base, ok, ledger))

        // Another title, or the same codes from the file itself, is a separate account.
        assertTrue(LanguageIndexClient.contribute("imdb:tt0068646", listOf("en"), emptyList(), "name", open, base, ok, ledger))
        assertTrue(LanguageIndexClient.contribute(key, listOf("en"), emptyList(), "container", open, base, ok, ledger))
    }

    @Test fun `a contribution cut off after it left is not told again`() = runTest {
        val ledger = LanguageIndexClient.ContributionLedger()
        // The page closed while the POST was on its way: the worker may well have counted it.
        val cut = FakeHttp { throw CancellationException("the page closed") }
        try {
            LanguageIndexClient.contribute(key, listOf("en"), listOf("fr"), "name", open, base, cut, ledger)
            fail("the cancellation reaches the caller")
        } catch (_: CancellationException) {
        }
        assertEquals(1, cut.requests.size)

        val ok = replying(204)
        assertFalse(
            "nothing is left to tell",
            LanguageIndexClient.contribute(key, listOf("en"), listOf("fr"), "name", open, base, ok, ledger),
        )
        assertTrue("the same codes are not counted twice", ok.requests.isEmpty())
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test fun `two overlapping contributions never carry the same code`() = runTest {
        val ledger = LanguageIndexClient.ContributionLedger()
        val landed = CompletableDeferred<Unit>()
        val http = FakeHttp { landed.await(); LanguageIndexClient.Response(204, null) }

        val first = async { LanguageIndexClient.contribute(key, listOf("en", "ko"), emptyList(), "name", open, base, http, ledger) }
        runCurrent()
        val second = async { LanguageIndexClient.contribute(key, listOf("en", "ko", "fr"), emptyList(), "name", open, base, http, ledger) }
        runCurrent()
        landed.complete(Unit)

        assertTrue(first.await())
        assertTrue(second.await())
        assertEquals(
            listOf(listOf("en", "ko"), listOf("fr")),
            http.requests.map { JSONObject(requireNotNull(it.body)).getJSONArray("audioLangs").strings() },
        )
    }

    @Test fun `nothing is contributed when a gate is shut or there is nothing to say`() = runTest {
        val http = replying(204)
        val ledger = LanguageIndexClient.ContributionLedger()
        val codes = listOf("en")
        assertFalse(LanguageIndexClient.contribute(key, codes, codes, "name", open.copy(enabled = false), base, http, ledger))
        assertFalse(LanguageIndexClient.contribute(key, codes, codes, "name", open.copy(contribute = false), base, http, ledger))
        assertFalse(LanguageIndexClient.contribute(key, codes, codes, "name", open.copy(consented = false), base, http, ledger))
        assertFalse(LanguageIndexClient.contribute(key, listOf("und", ""), emptyList(), "name", open, base, http, ledger))
        assertFalse(LanguageIndexClient.contribute(key, codes, codes, "guess", open, base, http, ledger))
        assertTrue(http.requests.isEmpty())
    }

    // ---------------------------------------------------------------- gates and keys

    @Test fun `the gates read Apple's two flags with Apple's defaults`() {
        val asked = mutableListOf<Pair<String, Boolean>>()
        val gates = LanguageIndexClient.gates(
            isFeatureOn = { name, default -> asked += name to default; name != "languageIndexContribute" },
            consented = true,
            minSeen = 4,
        )
        assertEquals(listOf("languageIndex" to true, "languageIndexContribute" to true), asked)
        assertEquals(LanguageIndexClient.Gates(enabled = true, contribute = false, consented = true, minSeen = 4), gates)
    }

    @Test fun `only an IMDb title id has a content key`() {
        assertEquals("imdb:tt0111161", LanguageIndexClient.titleContentKey("tt0111161"))
        assertNull(LanguageIndexClient.titleContentKey("tmdb:movie:550"))
        assertNull(LanguageIndexClient.titleContentKey("kitsu:1"))
        assertNull(LanguageIndexClient.titleContentKey(""))
        assertNull(LanguageIndexClient.titleContentKey(null))
    }

    // ---------------------------------------------------------------- codes from names

    @Test fun `names split into audio claims and subtitle claims`() {
        val codes = LanguageIndexClient.audioSubCodes(
            listOf(
                "Movie.2019.1080p.WEB.English.Italian",
                "Movie 2019 VOSTFR 720p",
                "Movie 2019 1080p Korean ESubs",
                "Movie 2019 GERMAN subs",
                "Film 2019 Deutsch 1080p",
                "",
            ),
        )
        assertEquals(listOf("de", "en", "it"), codes.audio)
        assertEquals(listOf("de", "fr", "ko"), codes.sub)
    }

    // ---------------------------------------------------------------- chips

    @Test fun `chip vectors`() {
        val vectors = JSONObject(fixture("chip-vectors-v1.json"))
        assertEquals(1, vectors.getInt("schemaVersion"))
        val cases = vectors.getJSONArray("cases")
        assertTrue(cases.length() >= 10)
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val chips = LanguageIndexClient.verifiedAvailabilityChips(
                observedAudio = case.getJSONArray("claimedAudio").strings(),
                observedSub = case.getJSONArray("claimedSub").strings(),
                availability = case.optJSONObject("availability")?.let(::availability),
                tmdbSpoken = case.optJSONArray("tmdbSpoken")?.strings()?.toSet(),
                minSeen = case.getInt("minSeen"),
                limit = case.getInt("limit"),
                verifiedAudio = case.optJSONArray("verifiedAudio")?.strings().orEmpty(),
                verifiedSub = case.optJSONArray("verifiedSub")?.strings().orEmpty(),
                label = { LanguageIndexClient.displayLabel(it, Locale.ENGLISH) },
            )
            assertEquals(case.getString("name"), case.getJSONArray("expected").strings(), chips.map { it.code })
        }
    }

    @Test fun `a huge community count never wraps round into a contradiction`() = runTest {
        val huge = FakeHttp {
            LanguageIndexClient.Response(200, """{"audioLangs":{"en":2147483647},"subLangs":{"en":1,"eng":5},"seenCount":5}""")
        }
        val availability = LanguageIndexClient.fetch(key, open, base, huge)
        assertNotNull(availability)

        val chips = LanguageIndexClient.verifiedAvailabilityChips(
            observedAudio = listOf("en"),
            observedSub = emptyList(),
            availability = availability,
            tmdbSpoken = setOf("ko"),
            minSeen = 3,
            label = { LanguageIndexClient.displayLabel(it, Locale.ENGLISH) },
        )
        assertEquals("the community has seen English more than enough", listOf("EN"), chips.map { it.code })
    }

    @Test fun `chips carry the viewer's own name for each language`() {
        val chips = LanguageIndexClient.availabilityChips(
            observedAudio = listOf("ko", "en"),
            observedSub = listOf("pt-BR"),
            availability = null,
            limit = 8,
            label = { LanguageIndexClient.displayLabel(it, Locale.ENGLISH) },
        )
        assertEquals(listOf("English", "Korean", "Portuguese"), chips.map { it.label })
        assertEquals("Français", LanguageIndexClient.displayLabel("fr", Locale.FRENCH))
        assertEquals("ZZ", LanguageIndexClient.displayLabel("zz", Locale.ENGLISH))
    }

    @Test fun `a three letter code the shared table lacks keeps its own language's name`() {
        val chips = LanguageIndexClient.availabilityChips(
            observedAudio = emptyList(),
            observedSub = emptyList(),
            availability = LanguageIndexClient.LanguageAvailability(
                audioLangs = mapOf("yue" to 3, "tat" to 2, "jav" to 1),
                subLangs = emptyMap(),
                seenCount = 6,
            ),
            label = { LanguageIndexClient.displayLabel(it, Locale.ENGLISH) },
        )
        assertEquals(listOf("Cantonese", "Tatar", "Javanese"), chips.map { it.label })
    }

    private fun availability(json: JSONObject) = LanguageIndexClient.LanguageAvailability(
        audioLangs = json.getJSONObject("audioLangs").counts(),
        subLangs = json.getJSONObject("subLangs").counts(),
        seenCount = json.getInt("seenCount"),
    )

    private fun JSONObject.counts(): Map<String, Int> = keys().asSequence().associateWith { getInt(it) }

    private fun JSONArray.strings(): List<String> = (0 until length()).map { getString(it) }
}
