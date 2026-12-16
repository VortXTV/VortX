package com.vortx.android.usenet

import org.json.JSONObject
import com.vortx.android.config.RemoteConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import com.vortx.android.usenet.UsenetReleaseMemory.Verdict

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
    fun installingAConfigReconcilesEachLocalFeatureAndRevokesPendingRepair() {
        val validate = RemoteConfig::class.java.getDeclaredMethod("validate", JSONObject::class.java)
            .apply { isAccessible = true }
        val install = RemoteConfig::class.java.getDeclaredMethod("installSnapshot", RemoteConfig.Snapshot::class.java)
            .apply { isAccessible = true }
        val before = RemoteConfig.current()
        val previousMemory = UsenetReleaseMemory.installed()
        fun update(key: String? = null) {
            val features = JSONObject()
            if (key != null) features.put(key, false)
            install.invoke(RemoteConfig, validate.invoke(RemoteConfig, JSONObject().put("features", features)))
        }
        try {
            val memory = UsenetReleaseMemory(Saved(), nativeFeatures = 7)
            update("releaseOutcomes")
            RemoteConfig.installReleaseMemory(memory)
            assertFalse(memory.releaseOutcomes)
            update()
            assertTrue(memory.releaseOutcomes)
            update("releaseOutcomes")
            assertFalse(memory.releaseOutcomes)
            update()
            assertTrue(memory.releaseOutcomes)
            for (key in listOf("verifiedArchiveRepair", "protectedUsenetControl", RepairOptIn.FLAG)) {
                val previous = RepairOptIn.local.revision()
                update(key)
                assertTrue(key, previous !== RepairOptIn.local.revision())
                assertFalse(RepairOptIn.enabled(RemoteConfig.current()))
                val revoked = RepairOptIn.local.revision()
                update()
                assertTrue(RepairOptIn.enabled(RemoteConfig.current()))
                assertTrue(revoked === RepairOptIn.local.revision())
            }
        } finally {
            UsenetReleaseMemory.install(previousMemory)
            install.invoke(RemoteConfig, before)
        }
    }

    @Test
    fun scopedPlaybackNeedsACapableLocalEngineAndAnEnabledSwitch() {
        for (features in listOf(0, 1, 2, 3, 4, 5, 7, 9)) {
            val memory = UsenetReleaseMemory(Saved(), nativeFeatures = features)
            val supported = features in listOf(1, 3, 5, 7)
            assertEquals(supported, memory.releaseOutcomes)
            memory.setReleaseOutcomes(false)
            assertFalse(memory.releaseOutcomes)
            memory.setReleaseOutcomes(true)
            assertEquals(supported, memory.releaseOutcomes)
        }
    }

    @Test
    fun sameSecondGapRetiresPersistedFrameAndProofContainsNoUrls() {
        val saved = Saved()
        val memory = memory(saved, now = { start + 120 })
        val urls = listOf("https://one.example/private.nzb")
        val mount = "private playback mount"
        memory.setReleaseOutcomes(true)
        memory.admitFirstFrame(mount, urls, 2, memory.engineGeneration)
        memory.recordFirstFrame(mount, urls, 2)
        val encoded = checkNotNull(saved.value)
        assertFalse(encoded.contains("private"))
        fun reload() = memory(saved, now = { start + 300 }).also { it.setReleaseOutcomes(true) }
            .snapshot().verdict(urls, fileIdx = 2)
        assertEquals(Verdict.PLAYED, reload())
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(urls.first(), null, Verdict.DEAD,
            start / 1000, start / 1000 + 60)))
        assertEquals(Verdict.DEAD, memory.snapshot().verdict(urls, fileIdx = 2))
        assertNull(reload())
        memory.admitFirstFrame(mount, urls, 2, memory.engineGeneration)
        memory.recordFirstFrame(mount, urls, 2)
        assertNull("a same-second gap already held must also block persistence", reload())
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(urls.first(), hashA, Verdict.DEAD,
            start / 1000, start / 1000 + 60)))
        memory.engineAnswersStale(urls)
        memory.recordOpened(urls, hashB)
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(urls.first(), hashB, Verdict.PLAYED,
            start / 1000, start / 1000 + 60)))
        assertEquals("a redirected listing must not inherit its old gap", Verdict.OPENED, memory.verdict(urls))
    }

    @Test
    fun frameAdmissionsRetireWithTheOwnerAndRedirects() {
        var account = "a"
        val memory = UsenetReleaseMemory(Saved(), owner = { account }, now = { start })
        memory.setReleaseOutcomes(true)
        val urls = listOf("https://one.example/a", "https://two.example/b")
        fun admit() = memory.admitFirstFrame("mount", urls, 3, memory.engineGeneration)
        fun verdict() = memory.snapshot().verdict(urls, fileIdx = 3)
        admit()
        account = "b"
        memory.adoptOwner(account, true)
        memory.recordFirstFrame("mount", urls, 3)
        assertNull(verdict())
        memory.engineForgot(checkNotNull(memory.owedEngineForget))
        admit()
        memory.recordFirstFrame("other mount", urls, 3)
        assertNull(verdict())
        memory.recordFirstFrame("mount", urls, 3)
        assertEquals(Verdict.PLAYED, verdict())
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(urls.first(), hashB, null, 0, 0)))
        assertNull(verdict())
        admit()
        memory.clearDead()
        memory.recordFirstFrame("mount", urls, 3)
        assertNull(verdict())
    }

    @Test
    fun firstFrameIsScopedToThatSelectionAndLaterGapsWin() {
        var clock = start
        val memory = memory(now = { clock })
        val a = "https://one.example/one.nzb"
        val b = "https://two.example/two.nzb"
        fun answer(link: String, verdict: Verdict?, offset: Long) =
            UsenetReleaseMemory.EngineAnswer(link, hashA, verdict, start / 1000 + offset, start / 1000 + 120)
        fun verdict(urls: List<String>, file: Int? = 2) = memory.snapshot().verdict(urls, fileIdx = file)
        memory.recordPlayed(listOf(a), hashA)
        memory.link(listOf(b), hashA)
        assertEquals(Verdict.PLAYED, verdict(listOf(b)))
        memory.setReleaseOutcomes(true)
        val generation = memory.engineGeneration
        memory.applyEngineAnswers(listOf(answer(a, Verdict.PLAYED, 4), answer(b, null, 0)))
        clock += 10_000
        assertEquals(Verdict.OPENED, verdict(listOf(a)))
        assertNull(verdict(listOf(b)))
        memory.recordPlayed(listOf(b), null)
        assertNull(verdict(listOf(b)))
        memory.admitFirstFrame("mount", listOf(a, b), fileIdx = 2, generation = generation)
        memory.recordFirstFrame("mount", listOf(a, b), fileIdx = 2)
        assertEquals(Verdict.PLAYED, verdict(listOf(b, a)))
        assertEquals(Verdict.OPENED, verdict(listOf(a)))
        assertNull(verdict(listOf(b)))
        assertTrue(verdict(listOf(a, b), 3) != Verdict.PLAYED)
        assertTrue(verdict(listOf(a, b), null) != Verdict.PLAYED)
        memory.admitFirstFrame("mount", listOf(b), fileIdx = null, generation = generation)
        memory.recordFirstFrame("mount", listOf(b), fileIdx = null)
        assertNull(verdict(listOf(b), null))
        clock += 60_000
        memory.applyEngineAnswers(listOf(answer(a, Verdict.DEAD, 30)))
        assertNull(verdict(listOf(a, b)))
        assertEquals(Verdict.DEAD, verdict(listOf(a)))
        memory.engineAnswersStale(listOf(a))
        memory.applyEngineAnswers(listOf(answer(a, Verdict.PLAYED, 4)))
        assertEquals(Verdict.DEAD, verdict(listOf(a)))
        memory.applyEngineAnswers(listOf(answer(b, Verdict.DEAD, 32)))
        assertEquals(Verdict.DEAD, verdict(listOf(a, b)))
        val stale = memory.snapshot()
        memory.forgetAll()
        memory.admitFirstFrame("mount", listOf(a), fileIdx = 2, generation = generation)
        memory.recordFirstFrame("mount", listOf(a), fileIdx = 2)
        assertTrue(stale.isEmpty)
        assertNull(verdict(listOf(a)))
        memory.recordOpened(listOf(a, b), hashB)
        assertTrue(memory.knownPostHashes(listOf(a, b)).all { it == null })
    }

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
        assertTrue(played.contains("openings for 14 days") && !played.contains("Unavailable") && !played.contains("missing"))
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

        val opened = NativeNzbTransport.releaseReport(200, """{"key":"${"a".repeat(32)}","postHash":"$hashA"}""")
        assertFalse(NativeNzbTransport.releaseReport(200, """{"key":"abc","postHash":"$hashA"}""").opened)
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
    fun keyOnlyOpensAndPartialMissingReportsCannotChangePostHistory() {
        val memory = memory()
        val urls = listOf("https://indexer.example/nzb")
        memory.recordDead(urls, hashA)
        val before = memory.revision
        val keyOnly = NativeNzbTransport.releaseReport(200, """{"key":"${"a".repeat(32)}"}""")
        assertFalse(keyOnly.opened)
        val missing = NativeNzbTransport.ReleaseReport(hashB, missingOnEveryProvider = true, opened = false)
        val unknown = NativeNzbTransport.ReleaseReport(hashB, missingOnEveryProvider = false, opened = false)
        for (reports in listOf(listOf(missing, keyOnly), listOf(null, missing), listOf(missing, null),
            listOf(unknown, missing), listOf(missing, unknown), listOf(missing.copy(postHash = hashA), missing))) {
            memory.remember(urls, reports, opened = reports.last() == keyOnly)
            assertEquals(before, memory.revision)
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(urls))
            assertTrue(memory.staleEngineLinks().isEmpty())
        }
        memory.remember(urls, listOf(keyOnly.copy(postHash = hashA, opened = true)), opened = true)
        assertNull(memory.verdict(urls))
    }

    @Test
    fun forgettingDropsKnownHashesButAProviderEditKeepsThePostIdentity() {
        val urls = listOf("https://indexer.example/nzb")
        val memory = memory()
        memory.link(urls, hashA)
        memory.clearDead()
        assertEquals(listOf(hashA), memory.knownPostHashes(urls))
        memory.forgetAll()
        assertEquals(listOf(null), memory.knownPostHashes(urls))
    }

    @Test
    fun noInlineObserverCanRetainARetiredLocalVerdictUnderTheNewGeneration() = runBlocking {
        for (forget in listOf(false, true)) {
            val memory = memory()
            val urls = listOf("https://indexer.example/nzb")
            memory.recordDead(urls, hashA)
            val seen = mutableListOf<UsenetReleaseMemory.Snapshot>()
            val listener = launch(Dispatchers.Unconfined) {
                memory.changesFlow.collect { seen += memory.snapshot() }
            }
            try {
                assertEquals(UsenetReleaseMemory.Verdict.DEAD, seen.single().verdict(urls))
                if (forget) memory.forgetAll() else memory.clearDead()
                assertTrue(seen.size >= 2)
                for (snapshot in seen) assertNull(snapshot.verdict(urls))
            } finally { listener.cancelAndJoin() }
        }
    }

    @Test
    fun stalePositiveAndNegativeReportsCannotRepopulateForgottenOrRetiredMemory() {
        var owner = "viewer-a"
        val memory = UsenetReleaseMemory(Saved(), owner = { owner }, now = { start })
        val urls = listOf("https://indexer.example/nzb")
        val generation = memory.engineGeneration
        val missing = NativeNzbTransport.ReleaseReport(hashA, missingOnEveryProvider = true, opened = false)
        val opened = NativeNzbTransport.ReleaseReport(hashB, missingOnEveryProvider = false, opened = true)
        memory.rememberCurrent(owner, generation, urls, listOf(missing), false)
        assertEquals(listOf(hashA), memory.knownPostHashes(urls))
        memory.forgetAll()
        val next = memory.engineGeneration
        for (report in listOf(missing, opened)) {
            memory.rememberCurrent(owner, generation, urls, listOf(report), report.opened)
        }
        owner = "viewer-b"
        for (report in listOf(missing, opened)) {
            memory.rememberCurrent("viewer-a", next, urls, listOf(report), report.opened)
        }
        assertTrue(memory.staleEngineLinks().isEmpty())
        assertEquals(listOf(null), memory.knownPostHashes(urls))
        memory.rememberCurrent(owner, next, urls, listOf(opened), true)
        assertEquals(listOf(hashB), memory.knownPostHashes(urls))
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
