package com.vortx.android.usenet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The usenet release memory: the fixed failure vocabulary, the release report an engine that advertises it
 * returns with each create, the per-device memory and its lifetimes, the routed resolve's rule for what it
 * teaches the memory (never dead: the engine keeps that book), and clearing dead verdicts when a provider is
 * added or changed. Mirrors the Apple
 * `UsenetReleaseMemoryTests`.
 */
class UsenetVerdictMemoryTest {
    private val hashA = "a1".repeat(32)
    private val hashB = "b2".repeat(32)
    private val day = 86_400_000L
    private val start = 1_800_000_000_000L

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

    private fun memory(saved: Saved = Saved(), now: () -> Long = { start }) = UsenetReleaseMemory(saved, now = now)

    @Test
    fun aReleasePlayedThroughTorBoxAfterTheEngineFoundItMissingReadsPlayed() {
        var clock = start
        val memory = memory(now = { clock })
        val link = listOf("https://indexer.example/getnzb/torbox-played.nzb?apikey=K")
        val found = start / 1000
        val dead = UsenetReleaseMemory.EngineAnswer(link[0], hashB, UsenetReleaseMemory.Verdict.DEAD, found, found + 30 * 86_400)
        memory.applyEngineAnswers(listOf(dead))
        clock = start + 30_000
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(link))
        memory.engineAnswersStale(link)
        clock = start + 60_000
        memory.recordPlayed(link, null)
        memory.applyEngineAnswers(listOf(dead))
        clock = start + 120_000
        assertEquals("played on this device after the engine's dead verdict", UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(link))
        clock = start - 60_000
        memory.recordPlayed(link, null)
        clock = start + 120_000
        assertEquals("played before the engine found it missing", UsenetReleaseMemory.Verdict.DEAD, memory.verdict(link))
    }

    @Test
    fun aLinkTheEngineNamesAnotherPostForIsNoLongerTiedToThePostThatPlayed() {
        val memory = memory()
        val first = "https://indexer.example/getnzb/mirror-one.nzb?apikey=K"
        val second = "https://other.example/getnzb/mirror-two.nzb?apikey=K"
        memory.recordOpened(listOf(first, second), hashA)
        memory.recordPlayed(listOf(first, second), null)
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(listOf(first)))
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(first, hashB, null, 0, 0)))
        assertNull(memory.verdict(listOf(first)))
        assertEquals("the other mirror keeps its mark", UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(listOf(second)))
    }

    @Test
    fun theNotePromisesMissingReleasesOnlyWhereTheEngineMarksThem() {
        val played = UsenetReleaseMemory.rememberedReleasesNote(marksMissing = false)
        val full = UsenetReleaseMemory.rememberedReleasesNote(marksMissing = true)
        assertTrue(played.contains("played for 14 days") && !played.contains("Unavailable") && !played.contains("missing"))
        assertTrue(full.contains("Unavailable for 30 days") && !full.contains("clears the missing"))
    }

    @Test
    fun missingEverywhereIsItsOwnFixedFailure() {
        assertEquals(UsenetLocalFailure.MISSING_ON_EVERY_PROVIDER, UsenetLocalFailure.of("create_502_missing_on_every_provider"))
        assertEquals(UsenetLocalFailure.PROVIDERS_COULD_NOT_FETCH, UsenetLocalFailure.of("provider_unavailable"))
        assertEquals(UsenetLocalFailure.INCOMPLETE, UsenetLocalFailure.of("article_missing"))
        val message = UsenetFailureMessages.forLocalReason("missing_on_every_provider").orEmpty()
        assertTrue(message.contains("any of your usenet providers"))
        assertFalse(message.lowercase().contains("engine"))
        assertTrue(UsenetLocalFailure.cloudCanRecover("missing_on_every_provider"))
        assertFalse(UsenetLocalFailure.cloudCanRecover("nzb_indexer_error"))
    }

    @Test
    fun releaseReportsAreReadOnlyFromAnEngineThatAdvertisesThem() {
        assertTrue(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1,"outcomes":{"version":2}}"""))
        assertFalse(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1}"""))
        assertFalse(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1,"outcomes":{"version":1}}"""))
        assertFalse(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1,"outcomes":true}"""))
        assertFalse("the old guessed field is not read",
            NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1,"releaseOutcomes":{"version":1}}"""))

        val opened = NativeNzbTransport.releaseReport(200, """{"key":"abc","postHash":"$hashA"}""")
        assertEquals(NativeNzbTransport.ReleaseReport(hashA, missingOnEveryProvider = false, opened = true), opened)
        val missing = NativeNzbTransport.releaseReport(502, """{"error":"missing_on_every_provider","postHash":"$hashB"}""")
        assertEquals(NativeNzbTransport.ReleaseReport(hashB, missingOnEveryProvider = true, opened = false), missing)
        for (bad in listOf(hashA.dropLast(1), hashA.uppercase(), hashA + "0")) {
            assertNull(NativeNzbTransport.releaseReport(200, """{"key":"abc","postHash":"$bad"}""").postHash)
        }
        assertFalse(NativeNzbTransport.releaseReport(504, """{"error":"provider_timeout"}""").missingOnEveryProvider)
        assertFalse(NativeNzbTransport.releaseReport(502, """{"error":"missing_on_all_providers"}""").missingOnEveryProvider)
        assertFalse(NativeNzbTransport.releaseReport(502, "not json").missingOnEveryProvider)
    }

    @Test
    fun deadAndPlayedVerdictsKeepTheirLifetimes() {
        val saved = Saved()
        var now = start
        val memory = memory(saved) { now }
        val first = "https://indexer-one.example/api?t=get&id=1&apikey=SECRET-ONE"
        val second = "https://indexer-two.example/getnzb/xyz.nzb?r=SECRET-TWO"
        val third = "https://indexer-three.example/nzb/3"

        assertNull(memory.verdict(listOf(first)))
        memory.recordDead(listOf(first), hashA)
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(first)))
        memory.link(listOf(second), hashA)
        assertEquals("a second link to the same post shares the verdict", UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf(second)))
        assertNull(memory.verdict(listOf(third)))

        val restarted = memory(saved) { now }
        now = start + 29 * day
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, restarted.verdict(listOf(second)))
        now = start + 31 * day
        assertNull("a dead verdict lasts 30 days", restarted.verdict(listOf(first)))

        now = start
        restarted.recordPlayed(listOf(third), null)
        now = start + 13 * day
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, restarted.verdict(listOf(third)))
        now = start + 15 * day
        assertNull("a played mark lasts 14 days", restarted.verdict(listOf(third)))

        now = start
        restarted.recordDead(listOf(first), hashA)
        restarted.recordPlayed(listOf(third), null)
        restarted.clearDead()
        assertNull(restarted.verdict(listOf(first)))
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, restarted.verdict(listOf(third)))

        assertFalse("no NZB link or indexer key is saved", saved.value.orEmpty().contains("SECRET"))
        assertFalse(saved.value.orEmpty().contains("indexer-one"))

        restarted.forgetAll()
        assertNull(restarted.verdict(listOf(third)))
        assertNull(saved.value)
    }

    @Test
    fun theMemoryKeepsTheNewestReleasesWithinItsCapacity() {
        var now = start
        val memory = memory { now }
        for (index in 0 until UsenetReleaseMemory.CAPACITY + 50) {
            now = start + index
            memory.recordDead(listOf("https://indexer.example/nzb/$index"), null)
        }
        assertTrue(memory.recordCount <= UsenetReleaseMemory.CAPACITY)
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(listOf("https://indexer.example/nzb/${UsenetReleaseMemory.CAPACITY + 49}")))
        assertNull(memory.verdict(listOf("https://indexer.example/nzb/0")))
    }

    @Test
    fun aResolveNeverRecordsDeadItselfAndAsksTheEngineAgain() {
        val memory = memory()
        val link = listOf("https://indexer.example/api?t=get&id=7&apikey=KEY")
        val sibling = listOf("https://other.example/api?t=get&id=9&apikey=KEY2")
        val missing = NativeNzbTransport.ReleaseReport(hashA, missingOnEveryProvider = true, opened = false)
        val opened = NativeNzbTransport.ReleaseReport(hashA, missingOnEveryProvider = false, opened = true)

        val before = memory.revision
        memory.remember(link, listOf(null, null), opened = false)
        memory.remember(link, emptyList(), opened = false)
        assertEquals("an older engine teaches nothing", before, memory.revision)
        assertTrue(memory.staleEngineLinks().isEmpty())
        memory.remember(link, listOf(missing, missing), opened = false)
        assertNull("a missing release is never recorded dead from a report: the engine's own book says so", memory.verdict(link))
        assertEquals(0, memory.recordCount)
        assertTrue("the engine is asked about the release again", UsenetReleaseMemory.linkKey(link[0]) in memory.staleEngineLinks())
        assertEquals("the post the engine read is known for lookups by post", listOf(hashA), memory.knownPostHashes(link))
        memory.recordPlayed(sibling, hashA)
        assertEquals("a played mark for the post reaches every link tied to it", UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(link))
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(link[0], hashA, null, 0, 0)))
        assertTrue("the engine's answer settles the link", memory.staleEngineLinks().isEmpty())
        memory.remember(link, listOf(missing, opened), opened = true)
        assertTrue(UsenetReleaseMemory.linkKey(link[0]) in memory.staleEngineLinks())
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(link))
    }

    @Test
    fun eachRouteAttemptKeepsOnlyItsLastReport() {
        val attempts = UsenetReleaseMemory.Attempts()
        val strict = NativeNzbTransport.ReleaseReport(null, missingOnEveryProvider = false, opened = false)
        val retried = NativeNzbTransport.ReleaseReport(hashA, missingOnEveryProvider = true, opened = false)
        attempts.begin()
        attempts.heard(strict)
        attempts.heard(retried)
        attempts.begin()
        assertEquals(listOf(retried, null), attempts.reports)
        attempts.heard(retried)
        assertEquals(listOf(retried, retried), attempts.reports)
    }

    @Test
    fun deadVerdictsClearWhenAProviderIsAddedOrChanged() {
        val main = UsenetReleaseMemory.providerIdentity("news.example.com", 563, "me", true)
        val backup = UsenetReleaseMemory.providerIdentity("Bulk.Example.NET", 119, "me", false)
        assertEquals(main, UsenetReleaseMemory.providerIdentity("NEWS.example.com ", 563, "me", true))
        assertTrue(UsenetReleaseMemory.providersAddedOrChanged(listOf(main), listOf(main, backup)))
        assertTrue(UsenetReleaseMemory.providersAddedOrChanged(listOf(main),
            listOf(UsenetReleaseMemory.providerIdentity("news.example.com", 443, "me", true))))
        assertFalse(UsenetReleaseMemory.providersAddedOrChanged(listOf(main, backup), listOf(backup, main)))
        assertFalse(UsenetReleaseMemory.providersAddedOrChanged(listOf(main, backup), listOf(main)))
        assertTrue(UsenetReleaseMemory.providersAddedOrChanged(emptyList(), listOf(main)))
    }
}
