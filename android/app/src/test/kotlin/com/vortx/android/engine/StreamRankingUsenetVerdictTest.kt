package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SourcePin
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.usenet.UsenetReleaseMemory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Usenet releases this device remembers: a known-missing release sinks below every other row (never
 * hidden) and reads "Unavailable", a release that played reads "Opened", and with nothing remembered
 * the ranking is unchanged. Mirrors the Apple `UsenetReleaseRankingTests`.
 */
class StreamRankingUsenetVerdictTest {
    private val origin = requireNotNull(com.vortx.android.sources.SourcePinOrigin.local(
        "nzbindexer:5b04d89a-6c64-46e3-818d-6d9cff4975af"))
    private val pin = ResolvedPin(
        SourcePin("Usenet", "4K", "Remux", installation = requireNotNull(origin.token("viewer"))),
        SourcePinScope.ENTRY, "viewer",
    )

    private val prefs = SourcePrefsSnapshot.DEFAULT
    private val dead = StreamSource(id = "dead", addon = "Usenet", title = "2160p REMUX HDR Atmos",
        nzbUrl = "https://indexer.example/api?t=get&id=dead&apikey=KEY")
    private val fine = StreamSource(id = "fine", addon = "Usenet", title = "1080p WEB-DL",
        nzbUrl = "https://indexer.example/api?t=get&id=fine&apikey=KEY")
    private val other = StreamSource(id = "other", addon = "Usenet", title = "720p WEB-DL",
        nzbUrl = "https://indexer.example/api?t=get&id=other&apikey=KEY")
    private val torrent = StreamSource(id = "torrent", addon = "Torrents", title = "480p WEB",
        isTorrent = true, infoHash = "abcdef0123456789")
    private val groups = listOf(StreamGroup("Usenet", listOf(dead, fine, other), pinOrigin = origin), StreamGroup("Torrents", listOf(torrent)))

    private fun rememberedMemory(): UsenetReleaseMemory {
        var saved: String? = null
        val memory = UsenetReleaseMemory(object : UsenetReleaseMemory.Storage {
            override fun read(): String? = saved
            override fun write(value: String?) { saved = value }
            override fun readForgetOwed(): String? = null
            override fun writeForgetOwed(token: String?) = Unit
            override fun readBookOwner(): String? = null
            override fun writeBookOwner(owner: String) = Unit
        }) { 1_800_000_000_000L }
        memory.recordDead(dead.usenetUrls, null)
        memory.recordPlayed(fine.usenetUrls, null)
        return memory
    }

    private fun remembered() = rememberedMemory().snapshot()

    @Test
    fun playerAudioPreferenceCannotDisplaceLiveUsenetRowsWithMissingPosts() {
        val live = fine.copy(title = "English 1080p WEB-DL")
        val missing = dead.copy(title = "Japanese 1080p WEB-DL")
        val menu = com.vortx.android.player.PlayerSourceMenu(listOf(live, missing),
            listOf(StreamGroup("Usenet", listOf(live, missing))),
            com.vortx.android.sources.SourcePrefsSnapshot.DEFAULT, 1)
        StreamRanking.installReleases(remembered())
        try {
            assertEquals(listOf(live), menu.manual("ja"))
        } finally {
            StreamRanking.installReleases(UsenetReleaseMemory.Snapshot.EMPTY)
        }
    }

    @Test
    fun onlyAnExactRenderedFileReceivesThePlaybackStartedLabel() {
        val memory = rememberedMemory()
        memory.setReleaseOutcomes(true)
        val indexed = fine.copy(fileIdx = 2)
        memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(indexed.usenetUrls.single(), null,
            UsenetReleaseMemory.Verdict.PLAYED, 1_799_999_999L, 1_800_000_120L)))
        assertEquals("Opened", StreamRanking.releaseLabel(indexed, memory.snapshot()))
        memory.admitFirstFrame("native mount", indexed.usenetUrls, 2, memory.engineGeneration)
        memory.recordFirstFrame("native mount", indexed.usenetUrls, 2)
        assertEquals("Playback started", StreamRanking.releaseLabel(indexed, memory.snapshot()))
        assertEquals("Opened", StreamRanking.releaseLabel(fine, memory.snapshot()))
        memory.setReleaseOutcomes(false)
        assertEquals("Opened", StreamRanking.releaseLabel(indexed, memory.snapshot()))
    }

    @Test
    fun anInstalledOrHeldListCannotApplyRetiredLocalOrEngineMarks() {
        for (edit in listOf("forget", "providers", "owner")) {
            val memory = rememberedMemory()
            val now = 1_800_000_000L
            memory.applyEngineAnswers(listOf(UsenetReleaseMemory.EngineAnswer(other.usenetUrls.single(), null,
                UsenetReleaseMemory.Verdict.DEAD, now, now + 86400)))
            val held = memory.snapshot()
            StreamRanking.installReleases(held)
            try {
                for (row in listOf(dead, other)) assertEquals("Unavailable", StreamRanking.releaseLabel(row))
                when (edit) {
                    "forget" -> memory.forgetAll()
                    "providers" -> memory.clearDead()
                    else -> memory.ownerChanged()
                }
                for (row in listOf(dead, other)) {
                    assertNull(StreamRanking.releaseLabel(row))
                    assertNull(StreamRanking.releaseLabel(row, held))
                }
                if (edit == "providers") assertEquals("Opened", StreamRanking.releaseLabel(fine, memory.snapshot()))
            } finally { StreamRanking.installReleases(UsenetReleaseMemory.Snapshot.EMPTY) }
        }
    }

    @Test
    fun aSharedSavedOnlyVerdictCannotDemoteAnAddonProviderRow() {
        val releases = remembered()
        val addon = dead.copy(id = "addon", usenetServers = listOf("nntps://other.invalid:563/2"))
        val played = fine.copy(usenetServers = addon.usenetServers)
        val rows = listOf(StreamGroup("Usenet", listOf(dead, addon, other), pinOrigin = origin))
        fun verify(snapshot: UsenetReleaseMemory.Snapshot) {
            assertEquals("Unavailable", StreamRanking.releaseLabel(dead, snapshot))
            assertNull(StreamRanking.releaseLabel(addon, snapshot))
            assertEquals("Opened", StreamRanking.releaseLabel(played, snapshot))
            assertEquals(listOf("addon", "other", "dead"),
                StreamRanking.rankedFlat(rows, prefs, releases = snapshot).map { it.id })
            assertEquals("addon", StreamRanking.best(rows, prefs, releases = snapshot)?.id)
            assertEquals("dead", StreamRanking.best(groups, prefs, pin = pin, releases = snapshot)?.id)
        }
        verify(releases)
        StreamRanking.installReleases(releases)
        try {
            assertNull(StreamRanking.releaseLabel(addon))
            assertEquals("Unavailable", StreamRanking.releaseLabel(dead))
            assertEquals("Opened", StreamRanking.releaseLabel(played))
        } finally {
            StreamRanking.installReleases(UsenetReleaseMemory.Snapshot.EMPTY)
        }
    }

    @Test
    fun knownMissingReleasesAreListedLastButNeverHidden() {
        val releases = remembered()
        val before = StreamRanking.rankedGroups(groups, prefs)
        assertEquals("nothing remembered changes nothing", "dead", before.first().streams.first().id)

        val ranked = StreamRanking.rankedGroups(groups, prefs, releases = releases)
        val usenet = ranked.first { it.addon == "Usenet" }.streams.map { it.id }
        assertEquals(listOf("fine", "other", "dead"), usenet)
        assertEquals(4, ranked.sumOf { it.streams.size })
        assertEquals("fine", StreamRanking.best(groups, prefs, releases = releases)?.id)
        assertEquals("fine", StreamRanking.best(groups, continuity = "2160p", prefs = prefs, releases = releases)?.id)
        val candidates = StreamRanking.rankedCandidates(groups, continuity = null, prefs = prefs, releases = releases)
        assertEquals("torrent", candidates[candidates.size - 2].id)
        assertEquals("dead", candidates.last().id)
        val flat = StreamRanking.rankedFlat(groups, prefs, releases = releases)
        assertEquals("dead", flat.last().id)
    }

    @Test
    fun addonOrderKeepsItsOrderButStillListsMissingReleasesLast() {
        val releases = remembered()
        val addonOrder = prefs.copy(useAddonOrder = true)
        val ranked = StreamRanking.rankedGroups(groups, addonOrder, releases = releases)
        assertEquals(listOf("fine", "other", "dead"), ranked.first().streams.map { it.id })
        assertEquals("torrent", ranked.last().streams.single().id)
        assertEquals("fine", StreamRanking.best(groups, addonOrder, releases = releases)?.id)
        assertEquals("dead", StreamRanking.rankedCandidates(groups, continuity = null, prefs = addonOrder,
            releases = releases).last().id)
    }

    @Test
    fun addonOrderWithoutAPinStopsAtTheFirstUsableRow() {
        val ordered = prefs.copy(useAddonOrder = true)
        val releases = remembered()
        val rows = object : AbstractList<StreamSource>() {
            override val size = 800
            override fun get(index: Int): StreamSource = when (index) {
                0 -> dead
                1 -> fine
                else -> error("Read past the first live add-on result")
            }
        }
        val list = listOf(StreamGroup("Usenet", rows))
        assertEquals(fine, StreamRanking.best(list, ordered, releases = releases))
        assertEquals(fine, StreamRanking.best(list, continuity = "4K", prefs = ordered, releases = releases))
    }

    @Test
    fun firstAddonChoiceStillAppliesDiagnosticsRefusalsAndViewerFilters() {
        fun row(label: String) = StreamSource(id = label, addon = "Test", title = label, url = "https://example.invalid/file")
        val hidden = listOf(row("1080p No streams found"), row("1080p HDCAM"), row("1080p hide-me"),
            row("720p"), row("1080p archive").copy(archive = StreamSource.Archive(0, null, emptyList())),
            row("1080p trailer").copy(url = null, ytId = "example"))
        val ordered = prefs.copy(useAddonOrder = true, isKids = true,
            includeTerms = listOf("1080p"), excludeTerms = listOf("hide-me"))
        val unavailable = listOf(StreamGroup("Test", hidden))
        val empty = UsenetReleaseMemory.Snapshot.EMPTY
        assertNull(StreamRanking.best(unavailable, ordered, releases = empty))
        assertEquals(fine, StreamRanking.best(unavailable + groups, ordered, releases = empty))
        assertEquals(fine, StreamRanking.best(unavailable + groups, continuity = null, prefs = ordered, releases = empty))
    }

    @Test
    fun addonOrderRespectsALatePinAndFallsBackToTheFirstEligibleMissingRelease() {
        val ordered = prefs.copy(useAddonOrder = true)
        val releases = remembered()
        val late = listOf(StreamGroup("Usenet", listOf(fine, dead), pinOrigin = origin))
        assertEquals(dead, StreamRanking.best(late, ordered, pin = pin, releases = releases))
        assertEquals(dead, StreamRanking.best(late, continuity = null, pin = pin, prefs = ordered, releases = releases))
        assertEquals(fine, StreamRanking.best(late, ordered.copy(excludeTerms = listOf("remux")), pin = pin, releases = releases))
        val filtered = ordered.copy(includeTerms = listOf("remux"))
        assertEquals(dead, StreamRanking.best(late, continuity = null, prefs = filtered, releases = releases))
    }

    @Test
    fun aPinnedReleaseStillWinsBecauseTheViewerChoseIt() {
        val releases = remembered()
        assertEquals("dead", StreamRanking.best(groups, prefs, pin = pin, releases = releases)?.id)
        assertEquals("dead", StreamRanking.rankedGroups(groups, prefs, pin = pin, releases = releases)
            .first { it.addon == "Usenet" }.streams.first().id)
    }

    @Test
    fun aListOfOnlyMissingReleasesStillOffersOne() {
        val releases = remembered()
        val onlyDead = listOf(StreamGroup("Usenet", listOf(dead)))
        assertEquals("dead", StreamRanking.best(onlyDead, prefs, releases = releases)?.id)
        assertEquals("dead", StreamRanking.best(onlyDead, prefs.copy(useAddonOrder = true), releases = releases)?.id)
    }

    @Test
    fun rowsSayWhatThisDeviceRemembers() {
        val releases = remembered()
        assertEquals("Unavailable", StreamRanking.releaseLabel(dead, releases))
        assertEquals("Opened", StreamRanking.releaseLabel(fine, releases))
        assertNull(StreamRanking.releaseLabel(other, releases))
        assertNull(StreamRanking.releaseLabel(torrent, releases))
        assertNull(StreamRanking.releaseLabel(dead, UsenetReleaseMemory.Snapshot.EMPTY))
        assertTrue(StreamRanking.sourceDetail(dead, releases).first.startsWith("Unavailable · "))
        assertTrue(StreamRanking.sourceDetail(fine, releases).first.startsWith("Opened · "))
        assertEquals(StreamRanking.sourceDetail(other), StreamRanking.sourceDetail(other, releases))
    }
}
