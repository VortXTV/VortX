package com.vortx.android.usenet

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.After
import org.junit.Test
import java.io.File

/**
 * The engine's usenet release outcome contract, read from the shared fixture both apps decode
 * (scripts/fixtures/usenet-release-outcomes-v1.json): the capability, the create answers and their fixed codes, the
 * POST /nzb/outcomes request and answer, and what the device memory makes of a dead verdict versus a dead hint.
 * The Apple runner decodes the same file (app/Tests/UsenetOutcomeContractTests.swift), so the two apps and the
 * engine cannot drift apart again. No server, provider account or saved app data.
 */
class UsenetOutcomeContractTest {
    private val fixture = JSONObject(listOf(File("../../scripts/fixtures/usenet-release-outcomes-v1.json"),
        File("scripts/fixtures/usenet-release-outcomes-v1.json")).first { it.exists() }.readText())
    private val lookup = fixture.getJSONObject("lookup")
    private val fixtureHash = "28a4d726c0ffee" + "0".repeat(50)
    private val now = 1_796_990_060_000L

    private class Saved : UsenetReleaseMemory.Storage {
        var value: String? = null
        override fun read(): String? = value
        override fun write(value: String?) { this.value = value }
        var forgetOwed: String? = null
        override fun readForgetOwed(): String? = forgetOwed
        override fun writeForgetOwed(token: String?) { forgetOwed = token }
        var bookOwner: String? = null
        override fun readBookOwner(): String? = bookOwner
        override fun writeBookOwner(owner: String) { bookOwner = owner }
    }

    private fun memory(clock: () -> Long = { now }) = UsenetReleaseMemory(Saved(), owner = { "contract" }, now = clock)
    private fun memory(saved: Saved) = UsenetReleaseMemory(saved, owner = { "contract" }) { now }

    private fun strings(array: JSONArray?): List<String> = array?.let { a -> (0 until a.length()).map { a.getString(it) } }.orEmpty()

    private fun kind(outcome: ReleaseOutcome?): String = when (outcome) {
        null -> "nothing"
        is ReleaseOutcome.Known -> "known"
        is ReleaseOutcome.Dead -> "dead"
        is ReleaseOutcome.Played -> "played"
        is ReleaseOutcome.DeadHint -> "deadHint"
    }

    private fun entry(from: String, expect: String): Any? {
        val entries = lookup.getJSONArray("entries")
        return (0 until entries.length()).map { entries.getJSONObject(it) }
            .first { it.getString("from") == from && it.getString("expect") == expect }.get("entry")
    }

    /** The posts entry that carries a dead outcome: the case a lookup by post hash must still read as a hint. */
    private fun postsEntryWithOutcome(outcome: String): Any? {
        val entries = lookup.getJSONArray("entries")
        return (0 until entries.length()).map { entries.getJSONObject(it) }
            .first { it.getString("from") == "posts" && it.optJSONObject("entry")?.optString("outcome") == outcome }.get("entry")
    }

    @Test fun `the engine's outcomes capability and fixed codes are the app's`() {
        val capabilities = fixture.getJSONObject("capabilities")
        val outcomes = capabilities.getJSONObject("outcomes")
        assertTrue(NativeNzbTransport.advertisesReleaseOutcomes(capabilities.toString()))
        val extended = JSONObject(capabilities.toString())
        extended.getJSONObject("outcomes").put("positiveEvidence", "opened")
        assertTrue(NativeNzbTransport.advertisesReleaseOutcomes(extended.toString()))
        val others = fixture.getJSONArray("notAdvertised")
        for (index in 0 until others.length()) {
            assertFalse("a capability the engine never sends ($index)",
                NativeNzbTransport.advertisesReleaseOutcomes(others.get(index).toString()))
        }
        assertEquals(outcomes.getString("missingCode"), NativeNzbTransport.MISSING_ON_EVERY_PROVIDER)
        assertEquals(outcomes.getString("lookup"), NativeNzbTransport.OUTCOMES_LOOKUP_PATH)
        assertEquals(outcomes.getString("forget"), NativeNzbTransport.OUTCOMES_FORGET_PATH)
        assertEquals("deadHint", outcomes.getString("hint"))
        assertEquals(outcomes.getLong("deadSeconds") * 1000, UsenetReleaseMemory.DEAD_LIFETIME_MS)
        assertEquals(outcomes.getLong("playedSeconds") * 1000, UsenetReleaseMemory.PLAYED_LIFETIME_MS)

        val missing = NativeNzbTransport.MISSING_ON_EVERY_PROVIDER
        assertEquals(UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER, UsenetLocalFailure.of(missing))
        assertEquals(UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER, UsenetLocalFailure.of("create_502_$missing"))
        assertNotEquals("the guessed code is gone", UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER,
            UsenetLocalFailure.of("missing_on_all_providers"))
        assertTrue("TorBox may still fetch a release missing on the viewer's own providers",
            UsenetLocalFailure.cloudCanRecover(missing))
        assertTrue(UsenetFailureMessages.forLocalReason(missing).orEmpty().contains("any of your usenet providers"))
    }

    @Test fun `every create answer reads as the contract says`() {
        val samples = fixture.getJSONArray("create")
        for (index in 0 until samples.length()) {
            val sample = samples.getJSONObject(index)
            val expect = sample.getJSONObject("expect")
            val report = NativeNzbTransport.releaseReport(sample.getInt("status"), sample.getJSONObject("body").toString())
            assertEquals("create answer $index", NativeNzbTransport.ReleaseReport(
                postHash = expect.opt("postHash") as? String,
                missingOnEveryProvider = expect.getBoolean("missingOnEveryProvider"),
                opened = expect.getBoolean("opened"),
            ), report)
        }
    }

    @Test fun `the lookup sends the engine's fields, never a provider account, inside the engine's limits`() {
        val request = lookup.getJSONObject("request")
        val links = strings(request.getJSONArray("nzbUrls"))
        val posts = strings(request.getJSONArray("postHashes"))
        val saved = "nntps://viewer:PROVIDER-SECRET@News.Example:563/8"
        val built = NativeNzbTransport.outcomeLookup(links, posts, listOf(saved))
        val text = NativeNzbTransport.outcomeLookupBody(built)
        val body = JSONObject(text)
        assertEquals(links, strings(body.getJSONArray("nzbUrls")))
        assertEquals(posts, strings(body.getJSONArray("postHashes")))
        assertFalse(text.contains("PROVIDER-SECRET") || text.contains("viewer") || text.contains("@"))
        assertEquals("the engine's own lookup sample, literally", strings(request.getJSONArray("servers")),
            strings(body.getJSONArray("servers")))
        assertTrue(request.keys().asSequence().toSet().containsAll(body.keys().asSequence().toSet()))

        val limit = lookup.getInt("maxEntries")
        val bytes = lookup.getInt("maxUrlBytes")
        val many = (0..limit).map { "https://indexer.example/nzb/$it" }
        val long = "https://indexer.example/nzb/" + "a".repeat(bytes)
        val bounded = NativeNzbTransport.outcomeLookup(many + long, posts + "nothex", emptyList())
        assertEquals(limit, bounded.nzbUrls.size)
        assertFalse(bounded.nzbUrls.contains(long))
        assertEquals(posts, bounded.postHashes)
        assertFalse("with no saved provider the engine judges by the providers it last used",
            JSONObject(NativeNzbTransport.outcomeLookupBody(bounded)).has("servers"))
    }

    @Test fun `the engine's answer reads entry by entry, and a hint is never dead`() {
        val request = lookup.getJSONObject("request")
        val built = NativeNzbTransport.outcomeLookup(strings(request.getJSONArray("nzbUrls")),
            strings(request.getJSONArray("postHashes")), emptyList())
        val answer = NativeNzbTransport.releaseOutcomes(200, lookup.getJSONObject("response").toString(), built)
        val expect = lookup.getJSONObject("expect")
        assertEquals(strings(expect.getJSONArray("links")), answer?.links?.map(::kind))
        assertEquals(strings(expect.getJSONArray("posts")), answer?.posts?.map(::kind))
        assertEquals(ReleaseOutcome.Dead(fixtureHash, 1_796_990_000L, 1_799_582_000L), answer?.links?.first())
        val entries = lookup.getJSONArray("entries")
        for (index in 0 until entries.length()) {
            val sample = entries.getJSONObject(index)
            val fromPosts = sample.getString("from") == "posts"
            val value = sample.get("entry").takeUnless { it == JSONObject.NULL }
            assertEquals("lookup entry $index", sample.getString("expect"),
                kind(NativeNzbTransport.releaseOutcome(value, fromPosts)))
        }
        assertNull("an answer that does not match the request order is dropped whole",
            NativeNzbTransport.releaseOutcomes(200, """{"links":[],"posts":[]}""", built))
        val invalid = lookup.getJSONObject("invalid")
        assertNull(NativeNzbTransport.releaseOutcomes(invalid.getInt("status"), invalid.getJSONObject("body").toString(), built))
    }

    @Test fun `a post that opened cannot speak for a known or hinted sibling`() {
        val links = listOf(ReleaseOutcome.Known(fixtureHash), ReleaseOutcome.DeadHint(fixtureHash, 1, 10))
        val outcomes = ReleaseOutcomes(links, listOf(ReleaseOutcome.Played(fixtureHash, 1, 10)))
        for (enabled in listOf(false, true)) {
            val answers = UsenetReleaseOutcomes.engineAnswers(listOf("a", "b"), listOf(null, null), outcomes,
                listOf(fixtureHash), releaseOutcomes = enabled)
            assertTrue(answers.size == 2 && answers.all { it.verdict == null })
        }
    }

    @Test fun `a dead verdict sinks only its own link and the device memory stays the fallback`() {
        val memory = memory()
        val deadLink = "https://indexer.example/getnzb/abc.nzb?apikey=K"
        val otherLink = "https://other-indexer.example/getnzb/same-post.nzb?apikey=K2"
        val playedLink = "https://indexer.example/getnzb/played.nzb?apikey=K"
        val unseenLink = "https://indexer.example/getnzb/unseen.nzb?apikey=K"
        memory.recordPlayed(listOf(unseenLink), null)
        memory.applyEngineAnswers(UsenetReleaseOutcomes.engineAnswers(
            urls = listOf(deadLink, otherLink, playedLink, unseenLink),
            knownPostHashes = listOf(null, null, null, null),
            outcomes = ReleaseOutcomes(
                links = listOf(NativeNzbTransport.releaseOutcome(entry("links", "dead"), false),
                    NativeNzbTransport.releaseOutcome(entry("links", "deadHint"), false),
                    NativeNzbTransport.releaseOutcome(entry("links", "played"), false), null),
                posts = emptyList()),
            postHashes = emptyList()))
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(deadLink)))
        assertNull("another link of the post with only a dead hint is never dead", memory.verdict(listOf(otherLink)))
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(listOf(playedLink)))
        assertEquals("a link the engine knows nothing about falls back to the device memory",
            UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(listOf(unseenLink)))
        assertNull("an engine verdict ends when the engine says it expires",
            memory(clock = { 1_799_582_001_000L }).also { later ->
                later.applyEngineAnswers(UsenetReleaseOutcomes.engineAnswers(listOf(deadLink), listOf(null),
                    ReleaseOutcomes(listOf(NativeNzbTransport.releaseOutcome(entry("links", "dead"), false)), emptyList()),
                    emptyList()))
            }.verdict(listOf(deadLink)))

        memory.applyEngineAnswers(UsenetReleaseOutcomes.engineAnswers(listOf(otherLink), listOf(fixtureHash),
            ReleaseOutcomes(listOf(null), listOf(NativeNzbTransport.releaseOutcome(postsEntryWithOutcome("dead"), true))),
            listOf(fixtureHash)))
        assertNull("a post looked up by its hash is never dead, even if an answer says so", memory.verdict(listOf(otherLink)))
        val snapshot = memory.snapshot()
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, snapshot.verdict(listOf(deadLink)))
        assertNull(snapshot.verdict(listOf(otherLink)))

        val before = memory.revision
        memory.engineAnswersStale(listOf(deadLink))
        assertNotEquals(before, memory.revision)
        assertTrue(UsenetReleaseMemory.linkKey(deadLink) in memory.staleEngineLinks())
        assertNull("a link the engine may have changed is asked again and not trusted meanwhile", memory.verdict(listOf(deadLink)))
        memory.forgetAll()
        assertNull("forgetting clears the engine's answers too", memory.verdict(listOf(playedLink)))
    }

    @Test fun `incomplete provider coverage asks nothing and learns no dead verdict`() = runBlocking {
        val link = "https://indexer.example/release.nzb"
        val good = "nntps://viewer:secret@secure.example:563/4"
        for (bad in listOf("nntp://viewer:secret@old.example:119/4", "malformed")) {
            val memory = memory()
            var queries = 0
            val engine = UsenetOutcomeEngine { request -> queries++; deadAnswer(request) }
            val lookups = UsenetOutcomeLookups(memory, engine, servers = { listOf(good, bad) })
            lookups.ask(listOf(link), "film", this)?.join()
            assertEquals(0, queries)
            assertNull(memory.verdict(listOf(link)))
        }
    }

    @Test fun `one source list asks once, marks rows before playback, and asks again only when needed`() = runBlocking {
        val memory = memory()
        val asked = ArrayList<NativeNzbTransport.OutcomeLookup>()
        var advertised = true
        var running = false
        val engine = UsenetOutcomeEngine { request ->
            if (!running) return@UsenetOutcomeEngine UsenetOutcomeEngine.Answer.Unreachable
            if (!advertised) return@UsenetOutcomeEngine UsenetOutcomeEngine.Answer.NotAdvertised
            asked += request
            val links = request.nzbUrls.map { link ->
                if (link.contains("dead")) ReleaseOutcome.Dead(fixtureHash, 1_796_990_000L, 1_799_582_000L) else null
            }
            UsenetOutcomeEngine.Answer.Answered(ReleaseOutcomes(links, request.postHashes.map { null }))
        }
        val lookups = UsenetOutcomeLookups(memory, engine, servers = { listOf("nntps://viewer:SECRET@news.example:563/8") })
        val dead = "https://indexer.example/getnzb/dead.nzb?apikey=K"
        val fine = "https://indexer.example/getnzb/fine.nzb?apikey=K"
        val later = "https://indexer.example/getnzb/later-dead.nzb?apikey=K"

        lookups.ask(listOf(dead, fine), "film", this)?.join()
        assertTrue("with no local engine running nothing is asked", asked.isEmpty())
        running = true
        lookups.ask(listOf(dead, fine), "film", this)?.join()
        assertEquals(listOf(listOf(dead, fine)), asked.map { it.nzbUrls })
        assertEquals(listOf("nntps://news.example:563/1"), asked.single().servers)
        assertTrue("an engine that answered marks releases missing on every provider", memory.engineMarksMissing)
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(dead)))
        assertNull(memory.verdict(listOf(fine)))

        lookups.ask(listOf(dead, fine), "film", this)?.join()
        assertEquals("the same list never asks twice for the same rows", 1, asked.size)
        lookups.ask(listOf(dead, fine, later), "film", this)?.join()
        assertEquals("a row that arrives later is asked on its own", listOf(later), asked.last().nzbUrls)
        memory.engineAnswersStale(listOf(fine))
        lookups.ask(listOf(dead, fine, later), "film", this)?.join()
        assertEquals("a row a play attempt may have changed is asked again", listOf(fine), asked.last().nzbUrls)
        lookups.ask(listOf(dead, fine), "next episode", this)?.join()
        assertEquals("a new source list asks again", listOf(dead, fine), asked.last().nzbUrls)

        advertised = false
        val count = asked.size
        lookups.ask(listOf(dead, fine), "older engine", this)?.join()
        lookups.ask(listOf(dead, fine), "older engine", this)?.join()
        assertEquals("an engine without outcomes is never asked", count, asked.size)
        assertFalse("an engine without outcomes never marks releases missing", memory.engineMarksMissing)

        advertised = true
        val addonRow = "https://addon.example/getnzb/own-servers.nzb?apikey=K"
        assertEquals("a row with its own add-on servers is never asked: a create tries those servers first",
            listOf(dead, fine), UsenetReleaseOutcomes.judgedLinks(listOf(listOf(dead, fine) to emptyList(),
                listOf(addonRow) to listOf("nntps://u:p@addon.example:563/4"))))
        val noProviders = UsenetOutcomeLookups(memory, engine, servers = { emptyList() })
        val before = asked.size
        noProviders.ask(listOf(dead, fine), "no providers", this)?.join()
        noProviders.ask(listOf(dead, fine), "no providers", this)?.join()
        assertEquals("with no saved provider the engine is never asked (its book may hold another account's providers)",
            before, asked.size)
    }

    @Test fun `every row case reads as the contract says, and an answer from before a forget is dropped`() {
        val cases = fixture.getJSONObject("rows").getJSONArray("cases")
        assertTrue(cases.length() >= 6)
        for (index in 0 until cases.length()) {
            val row = cases.getJSONObject(index)
            val entries = row.getJSONArray("links")
            val links = (0 until entries.length()).map { "https://mirror-$it.example/getnzb/row-$index.nzb?apikey=K" }
            val memory = memory()
            memory.applyEngineAnswers(UsenetReleaseOutcomes.engineAnswers(links, links.map { null },
                ReleaseOutcomes((0 until entries.length()).map { at ->
                    NativeNzbTransport.releaseOutcome(entries.get(at).takeUnless { it == JSONObject.NULL }, false)
                }, emptyList()), emptyList()))
            val wanted = row.get("expect").takeUnless { it == JSONObject.NULL } as? String
            assertEquals("row case $index", wanted, memory.verdict(links)?.wire)
        }

        val memory = memory()
        val link = "https://indexer.example/getnzb/before-boundary.nzb?apikey=K"
        val played = UsenetReleaseMemory.EngineAnswer(link, fixtureHash, UsenetReleaseMemory.Verdict.PLAYED,
            1_796_990_000L, 1_798_199_600L)
        val asked = memory.engineGeneration
        memory.forgetAll()
        memory.applyEngineAnswers(listOf(played), generation = asked)
        assertNull("an answer to a lookup asked before the memory was forgotten is dropped", memory.verdict(listOf(link)))
        memory.applyEngineAnswers(listOf(played), generation = memory.engineGeneration)
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(listOf(link)))
    }

    @Test fun pendingLookupsRetireWithTheGenerationAndTheExactLink() = runBlocking {
        for (change in listOf("providers", "create", "forget")) {
            val memory = memory()
            memory.setReleaseOutcomes(true)
            val url = "https://example.test/mirror.nzb"
            val waiting = CompletableDeferred<Unit>()
            val resume = CompletableDeferred<Unit>()
            var calls = 0
            val engine = UsenetOutcomeEngine {
                val first = calls++ == 0
                if (first) { waiting.complete(Unit); resume.await() }
                val result = if (first) ReleaseOutcome.Played(fixtureHash, 1_796_990_000L, 1_799_582_000L)
                    else ReleaseOutcome.Dead("ab".repeat(32), 1_796_990_010L, 1_799_582_000L)
                UsenetOutcomeEngine.Answer.Answered(ReleaseOutcomes(listOf(result), emptyList()))
            }
            val lookups = UsenetOutcomeLookups(memory, engine, servers = { listOf("nntps://news.example:563/1") })
            val first = checkNotNull(lookups.ask(listOf(url), "title", this))
            try {
                checkNotNull(withTimeoutOrNull(3_000) { waiting.await() })
                when (change) {
                    "providers" -> memory.clearDead()
                    "forget" -> memory.forgetAll()
                    else -> {
                        memory.engineAnswersStale(listOf(url))
                        memory.recordOpened(listOf(url), "ab".repeat(32))
                    }
                }
                val next = lookups.ask(listOf(url), "title", this)
                assertTrue("a new $change lookup must not wait on the obsolete one", next != null)
                next?.join()
            } finally {
                resume.complete(Unit)
                first.join()
            }
            assertEquals(2, calls)
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(url)))
            assertEquals(listOf("ab".repeat(32)), memory.knownPostHashes(listOf(url)))
        }
    }

    @Test fun cancelledBeforeLaunchLeavesNoPendingLookup() = runBlocking {
        val memory = memory()
        var calls = 0
        val lookups = UsenetOutcomeLookups(memory, UsenetOutcomeEngine {
            calls++
            UsenetOutcomeEngine.Answer.Unreachable
        }, servers = { listOf("nntps://news.example:563/1") })
        val urls = listOf("https://example.test/movie.nzb")
        val closed = CoroutineScope(Job().also { it.cancel() })
        lookups.ask(urls, "title", closed)?.join()
        lookups.ask(urls, "title", this)?.join()
        assertEquals(1, calls)
    }

    @After fun leaveAccounts() {
        UsenetOutcomeLookups.install(null)
        UsenetReleaseMemory.relaunchForTests()
    }

    private suspend fun settle(scope: CoroutineScope) {
        scope.coroutineContext[Job]!!.children.toList().forEach { it.join() }
    }

    @Test fun `leaving an account asks the engine to forget its device-wide book, and a forget no engine took is owed`() =
        runBlocking {
            UsenetReleaseMemory.activateAccount(null)
            val memory = memory()
            var forgot = 0
            var running = true
            val engine = object : UsenetOutcomeEngine {
                override suspend fun lookUp(request: NativeNzbTransport.OutcomeLookup): UsenetOutcomeEngine.Answer =
                    if (!running) UsenetOutcomeEngine.Answer.Unreachable
                    else UsenetOutcomeEngine.Answer.Answered(ReleaseOutcomes(
                        request.nzbUrls.map { ReleaseOutcome.Dead(fixtureHash, 1_796_990_000L, 1_799_582_000L) },
                        request.postHashes.map { null }))
                override fun isAvailable() = running
                override suspend fun forget(): Boolean { forgot += 1; return running }
            }
            val boundary = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val lookups = UsenetOutcomeLookups(memory, engine, servers = { listOf("nntps://news.example:563/1") },
                boundary = boundary)
            UsenetReleaseMemory.install(memory)
            UsenetOutcomeLookups.install(lookups)
            val link = "https://indexer.example/getnzb/previous-account.nzb?apikey=K"

            UsenetReleaseMemory.activateAccount("account-a")
            settle(boundary)
            assertEquals("signing in on the signed-out device forgets what the signed-out device played", 1, forgot)
            assertFalse(memory.engineForgetOwed)
            memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(link, fixtureHash,
                UsenetReleaseMemory.Verdict.DEAD, 1_796_990_000L, 1_799_582_000L)))
            val generation = memory.engineGeneration
            UsenetReleaseMemory.activateAccount("account-b")
            settle(boundary)
            assertEquals("another account asks the engine to forget its book", 2, forgot)
            assertNull(memory.verdict(listOf(link)))
            assertNotEquals("every open list asks the engine again", generation, memory.engineGeneration)

            running = false
            UsenetReleaseMemory.activateAccount(null)
            settle(boundary)
            assertEquals(3, forgot)
            assertTrue("a forget no engine could take is owed", memory.engineForgetOwed)
            running = true
            lookups.ask(listOf(link), "after sign-out", this)?.join()
            assertEquals("the next lookup asks the engine to forget first", 4, forgot)
            assertFalse(memory.engineForgetOwed)
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(link)))
        }

    @Test fun `a quit after leaving an account still owes the forget, and no engine verdict is taken until one forgot`() =
        runBlocking {
            UsenetReleaseMemory.activateAccount(null)
            val saved = Saved()
            val memory = memory(saved)
            UsenetReleaseMemory.install(memory)
            // No lookups are installed: the process quits before any engine is asked.
            UsenetReleaseMemory.activateAccount("account-a")
            UsenetReleaseMemory.activateAccount("account-b")
            assertTrue("leaving an account owes the engine forget at once", memory.engineForgetOwed)
            val relaunched = memory(saved)
            assertTrue("a quit before any engine took it still owes the forget at the next launch", relaunched.engineForgetOwed)
            val dead = "https://indexer.example/getnzb/dead-after-boundary.nzb?apikey=K"
            relaunched.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(dead, fixtureHash,
                UsenetReleaseMemory.Verdict.DEAD, 1_796_990_000L, 1_799_582_000L)), relaunched.engineGeneration)
            assertNull("while the forget is owed nothing the engine answers is taken", relaunched.verdict(listOf(dead)))
            val own = "https://indexer.example/getnzb/played-by-this-owner.nzb?apikey=K"
            relaunched.recordPlayed(listOf(own), null)
            assertEquals("the current owner's own marks still read", UsenetReleaseMemory.Verdict.PLAYED,
                relaunched.verdict(listOf(own)))

            // No engine runs, then one that refuses the forget, then one that takes it.
            var running = false
            var confirms = false
            var forgets = 0
            val asked = ArrayList<List<String>>()
            val engine = object : UsenetOutcomeEngine {
                override suspend fun lookUp(request: NativeNzbTransport.OutcomeLookup): UsenetOutcomeEngine.Answer {
                    if (!running) return UsenetOutcomeEngine.Answer.Unreachable
                    asked += request.nzbUrls
                    return deadAnswer(request)
                }
                override fun isAvailable() = running
                override suspend fun forget(): Boolean {
                    if (!running) return false
                    forgets += 1
                    return confirms
                }
            }
            val lookups = UsenetOutcomeLookups(relaunched, engine, servers = { listOf("nntps://news.example:563/1") })
            lookups.ask(listOf(dead), "after the boundary", this)?.join()
            assertTrue("with no engine running nothing is asked and the forget stays owed",
                asked.isEmpty() && relaunched.engineForgetOwed)
            running = true
            lookups.ask(listOf(dead), "after the boundary", this)?.join()
            assertEquals("a lookup asks the engine to forget first", 1, forgets)
            assertTrue("and asks nothing when it does not", asked.isEmpty())
            assertTrue("a failed forget keeps the debt, saved too", relaunched.engineForgetOwed && memory(saved).engineForgetOwed)
            assertNull(relaunched.verdict(listOf(dead)))
            confirms = true
            lookups.ask(listOf(dead), "after the boundary", this)?.join()
            assertEquals(2, forgets)
            assertEquals("once an engine takes the forget, the lookup asks", listOf(listOf(dead)), asked)
            assertFalse("the confirmed forget clears the debt, saved too",
                relaunched.engineForgetOwed || memory(saved).engineForgetOwed)
            assertEquals("and the engine's answer is taken", UsenetReleaseMemory.Verdict.DEAD, relaunched.verdict(listOf(dead)))
        }

    @Test fun `an account left before the memory loaded still owes the forget once the memory is installed`() {
        UsenetReleaseMemory.activateAccount(null)
        UsenetReleaseMemory.install(null)
        UsenetReleaseMemory.activateAccount("account-a")
        UsenetReleaseMemory.activateAccount(null)
        val saved = Saved()
        val memory = memory(saved)
        assertFalse(memory.engineForgetOwed)
        UsenetReleaseMemory.install(memory)
        assertTrue("the memory installed after the boundary owes the forget, saved too",
            memory.engineForgetOwed && memory(saved).engineForgetOwed)
        memory.owedEngineForget?.let(memory::engineForgot)
        val other = memory(saved)
        UsenetReleaseMemory.install(other)
        assertFalse("the forget is owed once, by the memory installed first after the boundary", other.engineForgetOwed)
    }

    @Test fun `a lookup during the boundary's forget takes nothing until a forget for the latest account change is confirmed, once`() =
        runBlocking {
            UsenetReleaseMemory.activateAccount(null)
            val saved = Saved()
            val memory = memory(saved)
            // Every forget the engine is asked waits for the reply the test gives it.
            val forgets = Channel<CompletableDeferred<Boolean>>(Channel.UNLIMITED)
            val asked = ArrayList<List<String>>()
            val engine = object : UsenetOutcomeEngine {
                override suspend fun lookUp(request: NativeNzbTransport.OutcomeLookup): UsenetOutcomeEngine.Answer {
                    synchronized(asked) { asked += request.nzbUrls }
                    return deadAnswer(request)
                }
                override fun isAvailable() = true
                override suspend fun forget(): Boolean {
                    val reply = CompletableDeferred<Boolean>()
                    forgets.send(reply)
                    return reply.await()
                }
            }
            suspend fun nextForget(what: String): CompletableDeferred<Boolean> =
                checkNotNull(withTimeoutOrNull(5_000) { forgets.receive() }) { what }
            val boundary = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val lookups = UsenetOutcomeLookups(memory, engine, servers = { listOf("nntps://news.example:563/1") },
                boundary = boundary)
            UsenetReleaseMemory.install(memory)
            UsenetOutcomeLookups.install(lookups)
            val dead = "https://indexer.example/getnzb/dead-after-boundary.nzb?apikey=K"

            UsenetReleaseMemory.activateAccount("account-a")
            nextForget("signing in on the signed-out device asks the engine to forget").complete(true)
            settle(boundary)
            assertFalse(memory.engineForgetOwed)
            UsenetReleaseMemory.activateAccount("account-b")
            val first = nextForget("leaving an account asks the engine to forget")
            val during = lookups.ask(listOf(dead), "during the forget", this)
            nextForget("a lookup while the boundary's forget runs asks the engine to forget first").complete(false)
            during?.join()
            assertTrue("a lookup that starts while the forget runs asks and takes nothing until a forget is confirmed",
                synchronized(asked) { asked.isEmpty() } && memory.verdict(listOf(dead)) == null && memory.engineForgetOwed)

            // A second account change while the first one's forget still runs, and no engine takes its own.
            UsenetReleaseMemory.activateAccount("account-c")
            nextForget("the second account change asks the engine to forget").complete(false)
            first.complete(true)
            settle(boundary)
            assertTrue("the first of two quick account changes confirming its forget does not pay the second one's",
                memory.engineForgetOwed && memory(saved).engineForgetOwed)

            // A lookup pays the debt while the boundary's own forget runs. The boundary's confirmation after that
            // changes nothing: the debt is cleared once.
            UsenetReleaseMemory.activateAccount("account-d")
            val third = nextForget("the third account change asks the engine to forget")
            val paying = lookups.ask(listOf(dead), "paying the forget", this)
            nextForget("the lookup asks the engine to forget first").complete(true)
            paying?.join()
            assertEquals("a lookup during the boundary's forget pays the debt itself, then asks",
                listOf(listOf(dead)), synchronized(asked) { asked.toList() })
            assertFalse(memory.engineForgetOwed)
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(dead)))
            val settled = memory.revision
            third.complete(true)
            settle(boundary)
            assertEquals("the boundary's own confirmation after that changes nothing", settled, memory.revision)
            assertFalse("the debt is cleared once, and stays cleared after a restart",
                memory.engineForgetOwed || memory(saved).engineForgetOwed)
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(dead)))
        }

    @Test fun `the boundary closes the previous owner's operations, and the engine forgets only once it took their cancels`() =
        runBlocking {
            UsenetReleaseMemory.activateAccount(null)
            val memory = memory()
            val steps = java.util.Collections.synchronizedList(ArrayList<String>())
            val cancelsTaken = CompletableDeferred<Unit>().also { it.complete(Unit) }
            var gate = cancelsTaken
            val engine = object : UsenetOutcomeEngine {
                override suspend fun lookUp(request: NativeNzbTransport.OutcomeLookup) = deadAnswer(request)
                override fun isAvailable() = true
                override fun retireOperations() { steps += if (memory.engineForgetOwed) "retire after owing" else "retire" }
                override suspend fun settleOperations() {
                    steps += "settle"
                    gate.await()
                    steps += "settled"
                }
                override suspend fun forget(): Boolean { steps += "forget"; return true }
            }
            val boundary = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val lookups = UsenetOutcomeLookups(memory, engine, servers = { listOf("nntps://news.example:563/1") },
                boundary = boundary)
            UsenetReleaseMemory.install(memory)
            UsenetOutcomeLookups.install(lookups)
            UsenetReleaseMemory.activateAccount("account-a")
            settle(boundary)
            assertFalse(memory.engineForgetOwed)
            steps.clear()
            gate = CompletableDeferred()
            suspend fun waitForSettles(count: Int) = checkNotNull(withTimeoutOrNull(5_000) {
                while (synchronized(steps) { steps.count { it == "settle" } } < count) kotlinx.coroutines.delay(10)
            }) { "settle $count" }

            UsenetReleaseMemory.activateAccount("account-b")
            waitForSettles(1)
            assertEquals("the boundary closes every operation before it owes the forget, then waits for their cancels",
                listOf("retire", "settle"), synchronized(steps) { steps.toList() })
            assertTrue(memory.engineForgetOwed)
            val dead = "https://indexer.example/getnzb/dead-after-boundary.nzb?apikey=K"
            val lookup = lookups.ask(listOf(dead), "while the cancels are on their way", this)
            waitForSettles(2)
            assertFalse("nothing asks the engine to forget while a cancel is still on its way",
                synchronized(steps) { "forget" in steps })
            assertTrue(memory.engineForgetOwed)
            gate.complete(Unit)
            settle(boundary)
            lookup?.join()
            val done = synchronized(steps) { steps.toList() }
            assertTrue("once the engine took every cancel it is asked to forget: $done",
                done.indexOf("settled") in 0 until done.indexOf("forget"))
            assertFalse("and the debt is paid", memory.engineForgetOwed)
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(dead)))
        }

    /** The first run of the app: [account] signs in, and an engine confirms the forget that owed. */
    private fun firstRun(saved: Saved, account: String?) {
        UsenetReleaseMemory.relaunchForTests()
        val memory = memory(saved)
        UsenetReleaseMemory.install(memory)
        UsenetReleaseMemory.activateAccount(account)
        memory.owedEngineForget?.let(memory::engineForgot)
        assertFalse(memory.engineForgetOwed)
    }

    @Test fun `a launch whose first owner is not the one the engine's book was left by owes the forget`() {
        // The process died after account B's session was saved and before the boundary owed the forget, so this
        // launch restores B while the engine's book still holds what account A played and lost.
        for (installFirst in listOf(true, false)) {
            val saved = Saved()
            firstRun(saved, "account-a")
            UsenetReleaseMemory.relaunchForTests()
            val relaunched = memory(saved)
            if (installFirst) UsenetReleaseMemory.install(relaunched)
            UsenetReleaseMemory.activateAccount("account-b")
            if (!installFirst) UsenetReleaseMemory.install(relaunched)
            assertTrue("the first owner of a launch differs from the book's last one (memory installed " +
                (if (installFirst) "first" else "last") + ")", relaunched.engineForgetOwed)
            assertTrue("saved too", memory(saved).engineForgetOwed)
            val dead = "https://indexer.example/getnzb/left-by-account-a.nzb?apikey=K"
            relaunched.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(dead, fixtureHash,
                UsenetReleaseMemory.Verdict.DEAD, 1_796_990_000L, 1_799_582_000L)), relaunched.engineGeneration)
            assertNull("account B never reads account A's book", relaunched.verdict(listOf(dead)))
        }
        // A launch that comes up signed out after the sign-out's boundary was cut short owes it too.
        val saved = Saved()
        firstRun(saved, "account-a")
        UsenetReleaseMemory.relaunchForTests()
        val signedOut = memory(saved)
        UsenetReleaseMemory.install(signedOut)
        UsenetReleaseMemory.activateAccount(null)
        assertTrue("a signed-out launch after account A owes the forget", signedOut.engineForgetOwed)
    }

    @Test fun `a launch with an unreadable session and then another account's sign-in owes the forget`() {
        val saved = Saved()
        firstRun(saved, "account-a")
        UsenetReleaseMemory.relaunchForTests()
        val relaunched = memory(saved)
        UsenetReleaseMemory.install(relaunched)
        // The saved session could not be read at launch: no account is named.
        UsenetReleaseMemory.activateAccount(null)
        relaunched.owedEngineForget?.let(relaunched::engineForgot)
        UsenetReleaseMemory.activateAccount("account-b")
        assertTrue("signing in as account B owes the forget of what account A left", relaunched.engineForgetOwed)
    }

    @Test fun `the same owner at the next launch owes nothing`() {
        val saved = Saved()
        firstRun(saved, "account-a")
        UsenetReleaseMemory.relaunchForTests()
        val relaunched = memory(saved)
        UsenetReleaseMemory.activateAccount("account-a")
        UsenetReleaseMemory.install(relaunched)
        assertFalse("account A keeps the engine's book across a launch", relaunched.engineForgetOwed)
    }

    @Test fun `a debt the device store did not commit is owed again at the next launch`() {
        val preferences = FailingPreferences()
        val storage = UsenetReleaseMemory.PreferencesStorage(preferences)
        assertTrue("a commit that did not reach the disk is reported",
            runCatching { storage.writeForgetOwed("token") }.isFailure)
        UsenetReleaseMemory.relaunchForTests()
        val memory = UsenetReleaseMemory(storage, owner = { "contract" }) { now }
        UsenetReleaseMemory.install(memory)
        UsenetReleaseMemory.activateAccount("account-a")
        UsenetReleaseMemory.activateAccount("account-b")
        assertTrue("the debt is held in memory", memory.engineForgetOwed)
        UsenetReleaseMemory.relaunchForTests()
        val relaunched = UsenetReleaseMemory(storage, owner = { "contract" }) { now }
        UsenetReleaseMemory.install(relaunched)
        UsenetReleaseMemory.activateAccount("account-b")
        assertTrue("nothing was saved, so the next launch owes the forget again", relaunched.engineForgetOwed)
    }

    /** A device store whose debt commit fails while every other write lands, as a disk that fills between two commits. */
    private class DebtCommitFails : UsenetReleaseMemory.Storage {
        var value: String? = null
        override fun read(): String? = value
        override fun write(value: String?) { this.value = value }
        override fun readForgetOwed(): String? = null
        override fun writeForgetOwed(token: String?) {
            check(token == null) { "The usenet release memory was not saved" }
        }
        var bookOwner: String? = null
        override fun readBookOwner(): String? = bookOwner
        override fun writeBookOwner(owner: String) { bookOwner = owner }
    }

    @Test fun `an owner is saved as the book's only once the forget it owes is on disk`() {
        val storage = DebtCommitFails()
        UsenetReleaseMemory.relaunchForTests()
        val memory = UsenetReleaseMemory(storage, owner = { "contract" }) { now }
        UsenetReleaseMemory.install(memory)
        UsenetReleaseMemory.activateAccount("account-a")
        UsenetReleaseMemory.activateAccount("account-b")
        assertTrue("the debt is held in memory", memory.engineForgetOwed)
        assertNull("no owner is saved as the book's while the forget it owes is not on disk", storage.bookOwner)
        UsenetReleaseMemory.relaunchForTests()
        val relaunched = UsenetReleaseMemory(storage, owner = { "contract" }) { now }
        UsenetReleaseMemory.install(relaunched)
        UsenetReleaseMemory.activateAccount("account-b")
        assertTrue("the same owner at the next launch still owes the forget that was never saved",
            relaunched.engineForgetOwed)
    }

    /** Device preferences whose every commit fails, as a full or read-only disk does. */
    private class FailingPreferences : android.content.SharedPreferences {
        private val values = HashMap<String, Any?>()
        override fun getAll(): MutableMap<String, *> = HashMap(values)
        override fun getString(key: String?, defValue: String?): String? = values[key] as? String ?: defValue
        override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? = defValues
        override fun getInt(key: String?, defValue: Int): Int = defValue
        override fun getLong(key: String?, defValue: Long): Long = defValue
        override fun getFloat(key: String?, defValue: Float): Float = defValue
        override fun getBoolean(key: String?, defValue: Boolean): Boolean = defValue
        override fun contains(key: String?): Boolean = values.containsKey(key)
        override fun registerOnSharedPreferenceChangeListener(
            listener: android.content.SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
        override fun unregisterOnSharedPreferenceChangeListener(
            listener: android.content.SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
        override fun edit(): android.content.SharedPreferences.Editor = object : android.content.SharedPreferences.Editor {
            override fun putString(key: String?, value: String?) = this
            override fun putStringSet(key: String?, values: MutableSet<String>?) = this
            override fun putInt(key: String?, value: Int) = this
            override fun putLong(key: String?, value: Long) = this
            override fun putFloat(key: String?, value: Float) = this
            override fun putBoolean(key: String?, value: Boolean) = this
            override fun remove(key: String?) = this
            override fun clear() = this
            override fun commit(): Boolean = false
            override fun apply() = Unit
        }
    }

    private fun deadAnswer(request: NativeNzbTransport.OutcomeLookup) = UsenetOutcomeEngine.Answer.Answered(ReleaseOutcomes(
        request.nzbUrls.map { link ->
            if (link.contains("dead")) ReleaseOutcome.Dead(fixtureHash, 1_796_990_000L, 1_799_582_000L) else null
        },
        request.postHashes.map { null }))

    @Test fun `forgetting remembered releases asks the engine to forget its own and the lists ask again`() = runBlocking {
        val memory = memory()
        var forgot = 0
        var running = false
        val engine = object : UsenetOutcomeEngine {
            override suspend fun lookUp(request: NativeNzbTransport.OutcomeLookup) = UsenetOutcomeEngine.Answer.Unreachable
            override fun isAvailable() = running
            override suspend fun forget(): Boolean { forgot += 1; return running }
        }
        val lookups = UsenetOutcomeLookups(memory, engine, servers = { emptyList() })
        val link = "https://indexer.example/getnzb/dead.nzb?apikey=K"
        assertFalse("with no local engine the control depends on this device's own marks", lookups.engineMayRemember)
        running = true
        assertTrue("a running engine may remember releases this screen cannot count", lookups.engineMayRemember)
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(link, fixtureHash, UsenetReleaseMemory.Verdict.DEAD,
            1_796_990_000L, 1_799_582_000L)))
        val generation = memory.engineGeneration
        lookups.forgetOnEngine(this).join()
        assertEquals("the engine is asked once to forget", 1, forgot)
        assertNull(memory.verdict(listOf(link)))
        assertNotEquals("every list asks the engine again", generation, memory.engineGeneration)
    }

    @Test fun `a forget cancelled on its way to the engine stays cancelled and pays nothing`() = runBlocking {
        UsenetReleaseMemory.activateAccount(null)
        val saved = Saved()
        val memory = memory(saved)
        UsenetReleaseMemory.install(memory)
        // No lookups are installed yet: the boundary only owes the forget.
        UsenetReleaseMemory.activateAccount("account-a")
        assertTrue(memory.engineForgetOwed)
        var asked = 0
        val engine = object : UsenetOutcomeEngine {
            override suspend fun lookUp(request: NativeNzbTransport.OutcomeLookup) = deadAnswer(request)
            override fun isAvailable() = true
            override suspend fun forget(): Boolean {
                asked += 1
                throw CancellationException("the call to the engine was cancelled")
            }
        }
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val lookups = UsenetOutcomeLookups(memory, engine, servers = { listOf("nntps://news.example:563/1") },
            boundary = scope)
        val link = "https://indexer.example/getnzb/played-by-this-owner.nzb?apikey=K"
        memory.recordPlayed(listOf(link), null)

        val atBoundary = checkNotNull(lookups.forgetAtAccountBoundary()).also { it.join() }
        assertTrue("the boundary's forget, cancelled on its way to the engine, ends cancelled", atBoundary.isCancelled)
        val fromSettings = lookups.forgetOnEngine(scope).also { it.join() }
        assertTrue("the viewer's forget, cancelled on its way to the engine, ends cancelled", fromSettings.isCancelled)
        assertEquals(2, asked)
        assertTrue("a cancelled forget pays no debt, saved too", memory.engineForgetOwed && memory(saved).engineForgetOwed)
        assertEquals("and forgets nothing on this device", UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(listOf(link)))
    }
}
