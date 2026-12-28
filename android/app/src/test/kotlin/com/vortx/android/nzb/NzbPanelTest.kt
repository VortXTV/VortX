package com.vortx.android.nzb

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.model.SourceMeasurement
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.UsenetReleaseMemory
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class NzbPanelTest {
    private val now = 1_800_000_000L
    private fun quota(vararg headers: Pair<String, String>, status: Int = 200) =
        NzbQuota.read(status, now, headers.toMap()::get)

    @Test fun readOnlyExplicitNumericQuotaAndUnambiguousReset() {
        val limits = quota("X-RateLimit-Remaining" to "0", "X-RateLimit-Limit" to "250",
            "X-RateLimit-Reset" to "1800000700", "Retry-After" to "120", status = 429)
        assertEquals(NzbQuota(0, 250, now + 700, now + 120), limits)
        assertNull(quota("Retry-After" to "120"))
        assertNull(quota("X-RateLimit-Remaining" to "-1", "X-RateLimit-Limit" to "0",
            "X-RateLimit-Reset" to "3600", "Retry-After" to "https://secret.invalid/key", status = 429))
        assertNull(quota("X-RateLimit-Remaining" to "6", "X-RateLimit-Limit" to "4"))
        assertNull(quota("X-RateLimit-Remaining" to "9.2", "X-RateLimit-Limit" to "50000000000000000000000000",
            "X-RateLimit-Reset" to "1800000000000", "Retry-After" to "9999999999999999999999999", status = 429))
        assertEquals(NzbQuota(null, null, null, now + 60), quota("Retry-After" to "60", status = 429))
        assertEquals(NzbQuota(17, null, null, null), quota("X-RateLimit-Remaining" to "17"))
    }

    @Test fun latestReportedQuotaStaysWithExactViewerRevisionAndSurvivesAReplyWithoutHeaders() = runBlocking {
        val scope = NzbIndexerStore.Scope(DebridOwnerToken(DebridOwnerScope.Account("fixture"), 1), "profile")
        val history = NzbIndexerActivity()
        val config = NzbIndexerConfig("a", "Private label", "https://index.invalid/api")
        var left = 3
        val client = NzbIndexerClient { _, _ ->
            val shown = if (left < 0) null else NzbQuota(left--, 100, now + 30, null)
            NzbHttpResponse(200, "<rss/>".toByteArray(), shown)
        }
        repeat(5) {
            val report = client.searchReport(config, "private", NzbSearch("Private title")) { true }
            assertTrue(report.result.isSuccess)
            history.record(scope, 1, "a", report)
        }
        val latest = requireNotNull(history.snapshot(scope, 1, "a"))
        assertEquals(NzbQuota(0, 100, now + 30, null), latest.quota)
        assertFalse(latest.paused)
        assertNull(history.snapshot(scope, 1, "b"))
        assertNull(history.snapshot(scope, 2, "a"))
        assertNull(history.snapshot(scope.copy(profileId = "other"), 1, "a"))
        assertNull(history.snapshot(scope.copy(owner = scope.owner.copy(generation = 2)), 1, "a"))
        assertFalse(latest.toString().contains("private", ignoreCase = true))
    }

    @Test fun manualQuotaOnlyAttachesToAnUnchangedSavedAccountAndDoesNotCountAsSearch() {
        val scope = NzbIndexerStore.Scope(DebridOwnerToken(DebridOwnerScope.Account("fixture"), 1), "profile")
        val history = NzbIndexerActivity()
        val saved = NzbIndexerConfig("a", "Fixture", "https://fixture.invalid/api")
        val observed = NzbQuota(23, 100, null, null)
        history.recordTest(scope, 1, saved, saved.copy(endpoint = "https://fixture.invalid/other"), false, observed)
        history.recordTest(scope, 1, saved, saved, true, observed)
        history.recordTest(scope, 1, null, saved, false, observed)
        assertNull(history.snapshot(scope, 1, "a"))
        history.recordTest(scope, 1, saved, saved, false, observed)
        assertEquals(NzbIndexerActivity.Snapshot(0, 0, 0, false, observed), history.snapshot(scope, 1, "a"))
    }

    @Test fun errorStatusAndOptionalManualTestCarryOnlyQuotaAlreadyReturned() = runBlocking {
        val config = NzbIndexerConfig("a", "Fixture", "https://index.invalid/api")
        val throttled = NzbQuota(0, 100, now + 30, now + 20)
        var calls = 0
        val client = NzbIndexerClient { _, _ -> calls++; NzbHttpResponse(429, byteArrayOf(), throttled) }
        val report = client.searchReport(config, "private", NzbSearch("Fixture")) { true }
        assertEquals(1, calls)
        assertTrue(report.refused)
        assertEquals(throttled, report.quota)
        val tester = NzbIndexerConnectionTest(transport = NzbTestTransport { _, _ ->
            calls++
            NzbTestReply.Http(429, byteArrayOf(), throttled)
        })
        assertEquals(throttled, tester.run(config.endpoint, "private").quota)
        assertEquals(2, calls)
        var current = true
        val stale = NzbIndexerConnectionTest(transport = NzbTestTransport { _, _ ->
            current = false
            NzbTestReply.Http(429, byteArrayOf(), throttled)
        })
        assertNull(stale.run(config.endpoint, "private") { current }.quota)
    }

    @Test fun editsRevokePendingDeliveryWithoutReadingTheEncryptedFileOnTheCaller() {
        val first = NzbIndexerEdits.witness()
        assertTrue(first())
        lateinit var during: () -> Boolean
        assertTrue(NzbIndexerEdits.write {
            assertFalse(first())
            during = NzbIndexerEdits.witness()
            assertFalse(during())
            true
        })
        assertFalse(during())
        assertFalse(first())
        val later = NzbIndexerEdits.witness()
        assertTrue(later())
        assertFalse(NzbIndexerEdits.write { false })
        assertFalse(later())
        assertTrue(NzbIndexerEdits.witness()())
    }

    @Test fun explicitNewznabSizeWinsInEitherOrderAndFallsBackOnlyWithinTheSameItem() {
        val rss = """<rss xmlns:newznab="https://fixture.invalid"><channel>
            <item><title>A</title><enclosure url="https://fixture.invalid/a" length="4"/>
                <newznab:attr name="size" value="9000000001"/></item>
            <item><title>B</title><newznab:attr name="size" value="12345"/>
                <enclosure url="https://fixture.invalid/b" length="56"/></item>
            <item><title>C</title><enclosure url="https://fixture.invalid/c"/></item>
            <item><title>D</title><newznab:attr name="size" value="-1"/>
                <enclosure url="https://fixture.invalid/d" length="10"/></item>
            <item><title>E</title><newznab:attr name="size" value="999999999999999999999"/>
                <enclosure url="https://fixture.invalid/e" length="42"/></item>
            <item><title>F</title><enclosure url="https://fixture.invalid/f" length="104"/>
                <enclosure url="http://fixture.invalid/no" length="2"/></item>
        </channel></rss>"""
        val result = NzbIndexerClient().parse(rss.toByteArray()) as NzbIndexerClient.Response.Releases
        assertEquals(listOf(9_000_000_001L, 12_345L, null, 10L, 42L, 104L), result.releases.map { it.sizeBytes })
    }

    private fun source(id: String, size: Long?) = StreamSource(id, "Fixture", "Cached · $id",
        nzbUrl = "https://fixture.invalid/$id", measurement = SourceMeasurement.Nzb(size))

    @Test fun sortingOnlyReordersDirectIndexerSlotsAndNeverTreatsTextAsAvailability() {
        val unknown = source("unknown", null)
        val larger = source("larger", 2_700_000_001L)
        val smaller = source("smaller", 2_700_000_000L)
        val peer = source("peer", 2_700_000_000L)
        val addon = source("addon", 5L).copy(measurement = null)
        val all = listOf(unknown, addon, smaller, larger, peer)
        fun sorted(sort: NzbOrder) = sort.arrange(all, UsenetReleaseMemory.Snapshot.EMPTY)
        assertSame(all, sorted(NzbOrder.ORIGINAL))
        assertEquals(listOf(larger, addon, smaller, peer, unknown), sorted(NzbOrder.LARGEST))
        assertEquals(listOf(smaller, addon, peer, larger, unknown), sorted(NzbOrder.SMALLEST))
        assertEquals(all, sorted(NzbOrder.AVAILABILITY))
        val max = source("max", Long.MAX_VALUE)
        assertEquals(listOf(max, unknown), NzbOrder.SMALLEST.arrange(listOf(unknown, max), UsenetReleaseMemory.Snapshot.EMPTY))
        val memory = UsenetReleaseMemory(object : UsenetReleaseMemory.Storage {
            private var saved: String? = null
            override fun read() = saved
            override fun write(value: String?) { saved = value }
            override fun readForgetOwed(): String? = null
            override fun writeForgetOwed(token: String?) = Unit
            override fun readBookOwner(): String? = null
            override fun writeBookOwner(owner: String) = Unit
        }) { now * 1_000 }
        memory.recordDead(smaller.usenetUrls, null)
        memory.recordPlayed(peer.usenetUrls, null)
        assertEquals(listOf(unknown, addon, larger, peer, smaller), NzbOrder.AVAILABILITY.arrange(all, memory.snapshot()))
        assertEquals(listOf(peer, addon, unknown, larger, smaller), NzbOrder.STATUS.arrange(all, memory.snapshot()))
        val ready = NzbOrder.AVAILABILITY.arrange(all, memory.snapshot()) { it === larger }
        assertEquals(listOf(larger, addon, unknown, peer, smaller), ready)
    }

    @Test fun previewUsesOnlyTheThreeLocalExamplesAndBoundsInputAndOutput() {
        val preview = NzbPreview("Example", "Moonrise", "1080p · 3 GB")
        assertEquals("Moonrise · Example\n1080p · 3 GB", preview.render("{title} · {provider}\n{description}"))
        assertNull(preview.render("{apiKey}"))
        assertNull(preview.render("{title"))
        assertNull(preview.render("   "))
        assertNull(preview.render("{title}".repeat(80)))
        assertNull(preview.render("https://fixture.invalid?key={provider}"))
        assertFalse(preview.render("{provider} {title}").isNullOrEmpty())
    }
}
