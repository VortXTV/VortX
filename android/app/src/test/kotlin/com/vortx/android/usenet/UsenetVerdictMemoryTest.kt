package com.vortx.android.usenet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The usenet release memory: the fixed failure vocabulary, the release report an engine that advertises it
 * returns with each create, the per-device memory and its lifetimes, the routed resolve's rule for what it
 * teaches the memory, and clearing dead verdicts when a provider is added or changed. Mirrors the Apple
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
    }

    private fun memory(saved: Saved = Saved(), now: () -> Long = { start }) = UsenetReleaseMemory(saved, now = now)

    @Test
    fun missingEverywhereIsItsOwnFixedFailure() {
        assertEquals(UsenetLocalFailure.MISSING_ON_ALL_PROVIDERS, UsenetLocalFailure.of("create_502_missing_on_all_providers"))
        assertEquals(UsenetLocalFailure.PROVIDERS_COULD_NOT_FETCH, UsenetLocalFailure.of("provider_unavailable"))
        assertEquals(UsenetLocalFailure.INCOMPLETE, UsenetLocalFailure.of("article_missing"))
        val message = UsenetFailureMessages.forLocalReason("missing_on_all_providers").orEmpty()
        assertTrue(message.contains("any of your usenet providers"))
        assertFalse(message.lowercase().contains("engine"))
        assertTrue(UsenetLocalFailure.cloudCanRecover("missing_on_all_providers"))
        assertFalse(UsenetLocalFailure.cloudCanRecover("nzb_indexer_error"))
    }

    @Test
    fun releaseReportsAreReadOnlyFromAnEngineThatAdvertisesThem() {
        assertTrue(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1,"releaseOutcomes":{"version":1}}"""))
        assertFalse(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1}"""))
        assertFalse(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1,"releaseOutcomes":{"version":2}}"""))
        assertFalse(NativeNzbTransport.advertisesReleaseOutcomes("""{"version":1,"releaseOutcomes":true}"""))

        val opened = NativeNzbTransport.releaseReport(200, """{"key":"abc","postHash":"$hashA","releaseVerdict":"played"}""")
        assertEquals(NativeNzbTransport.ReleaseReport(hashA, UsenetReleaseMemory.Verdict.PLAYED, missingOnAllProviders = false, opened = true), opened)
        val missing = NativeNzbTransport.releaseReport(502, """{"error":"missing_on_all_providers","postHash":"$hashB"}""")
        assertEquals(NativeNzbTransport.ReleaseReport(hashB, null, missingOnAllProviders = true, opened = false), missing)
        for (bad in listOf(hashA.dropLast(1), hashA.uppercase(), hashA + "0")) {
            val report = NativeNzbTransport.releaseReport(200, """{"key":"abc","postHash":"$bad","releaseVerdict":"maybe"}""")
            assertNull(report.postHash)
            assertNull(report.remembered)
        }
        assertFalse(NativeNzbTransport.releaseReport(504, """{"error":"provider_timeout"}""").missingOnAllProviders)
        assertFalse(NativeNzbTransport.releaseReport(502, "not json").missingOnAllProviders)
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
    fun aResolveRecordsDeadOnlyWhenEveryRouteFoundItMissing() {
        val memory = memory()
        val link = listOf("https://indexer.example/api?t=get&id=7&apikey=KEY")
        val missing = NativeNzbTransport.ReleaseReport(hashA, null, missingOnAllProviders = true, opened = false)
        val timedOut = NativeNzbTransport.ReleaseReport(hashA, null, missingOnAllProviders = false, opened = false)
        val opened = NativeNzbTransport.ReleaseReport(hashA, null, missingOnAllProviders = false, opened = true)
        val playedBefore = NativeNzbTransport.ReleaseReport(hashA, UsenetReleaseMemory.Verdict.PLAYED, missingOnAllProviders = false, opened = true)

        memory.remember(link, listOf(null, null), opened = false)
        assertEquals("an older engine teaches nothing", 0, memory.recordCount)
        memory.remember(link, emptyList(), opened = false)
        assertEquals("no own-provider attempt teaches nothing", 0, memory.recordCount)
        memory.remember(link, listOf(missing, timedOut), opened = false)
        assertNull(memory.verdict(link))
        memory.remember(link, listOf(missing, missing), opened = false)
        assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(link))
        memory.remember(link, listOf(missing, opened), opened = true)
        assertNull("a release that opened is no longer dead", memory.verdict(link))
        memory.remember(link, listOf(playedBefore), opened = true)
        assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(link))
    }

    @Test
    fun eachRouteAttemptKeepsOnlyItsLastReport() {
        val attempts = UsenetReleaseMemory.Attempts()
        val strict = NativeNzbTransport.ReleaseReport(null, null, missingOnAllProviders = false, opened = false)
        val retried = NativeNzbTransport.ReleaseReport(hashA, null, missingOnAllProviders = true, opened = false)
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
