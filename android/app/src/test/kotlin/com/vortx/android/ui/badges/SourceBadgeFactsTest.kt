package com.vortx.android.ui.badges

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.StreamSource
import com.vortx.android.player.playerSourceChoices
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class SourceBadgeFactsTest {
    private val torrent = StreamSource("handle", "Provider", "Movie 2026 1080p WEB-DL DV H.265",
        description = "Seeders: 12", isTorrent = true, infoHash = "a".repeat(40))

    @Test fun sampleAndTypedFilenamesUseTheRowReaderWithoutTransportOrCountAuthority() {
        val sample = badgePreviewFacts("Example.2026.2160p.Remux.DV.HEVC.Atmos.7.1.English.18.4 GB.mkv", true)
        assertEquals("4K", sample.quality)
        assertTrue("DV" in sample.pills && "ATMOS 7.1" in sample.pills)
        assertTrue("HEVC" in sample.facts && "Direct" in sample.facts && "18.4 GB" in sample.facts)
        assertFalse(sample.showsCached)
        val typed = badgePreviewFacts("File.1080p.WEB.AAC.Seeders: 50.mkv", false)
        assertEquals("1080p", typed.quality)
        assertNull(typed.seeders)
        assertFalse("Direct" in typed.facts)
        assertTrue(badgePreviewFacts("File.CAM.720p.mkv", false).pills.contains("CAM"))
    }

    @Test fun onlySupportedUncachedSwarmsAnnounceCounts() {
        for (source in listOf(
            torrent.copy(description = "⚡ Seeders: 12"), torrent.copy(description = "[RD+] Seeders: 12"),
            torrent.copy(accountConfirmedCacheRevision = 10), torrent.copy(url = "https://example.invalid"),
            torrent.copy(ytId = "clip"), torrent.copy(externalUrl = "other"), torrent.copy(nzbUrl = "nzb"),
            torrent.copy(nzbUrls = listOf("mirror")), torrent.copy(isMediaServer = true),
            torrent.copy(vortxProvider = "server"), torrent.copy(infoHash = null), torrent.copy(infoHash = "invalid"),
            torrent.copy(isTorrent = false),
        )) {
            val facts = StreamRanking.rowFacts(source)
            assertFalse(facts.factsLine.contains("seeder"))
            assertFalse(StreamRanking.spokenRowFacts(facts).contains("seeder"))
        }
    }

    @Test fun aProviderLabelOrAnAbsentCacheHitNeverProvesAnUncachedSwarm() {
        val noName = torrent.copy(title = "Seeders: 12")
        assertNull(StreamRanking.badgeFacts(noName).seeders)
        assertNull(StreamRanking.badgeFacts(noName.copy(filename = noName.title)).seeders)
        assertNull(StreamRanking.badgeFacts(noName.copy(filename = "Seeders: 14")).seeders)
        assertNull(StreamRanking.badgeFacts(torrent.copy(title = "Seeders:", description = "2025 WEB")).seeders)
        assertNull(StreamRanking.badgeFacts(torrent.copy(description = "Seeders: 1 500")).seeders)
        assertNull(StreamRanking.badgeFacts(torrent.copy(description = "Seeders: 12 | 1080p")).seeders)
        assertNull(StreamRanking.badgeFacts(torrent.copy(description = "👤 5 | 2.1 GB")).seeders)
    }

    @Test fun authoredTitlesStayReadableWithoutDuplicatingOrInventingASpokenCount() {
        val text = "The Bad Seed 2018 • 👤 33 | Seeders: 33 | Seeds 33 Peers 4"
        val spoken = com.vortx.android.ui.components.sourceRowSpokenLabel("Provider", text, "4K, 19 seeders")
        assertTrue("The Bad Seed 2018" in spoken)
        assertTrue("19 seeders" in spoken)
        val plural = com.vortx.android.ui.components.sourceRowSpokenLabel(
            "Provider", "The Bad Seeds 2018 | 1.2k seeders | 3e2 seeds | Seeds 212 Peers 9", null,
        )
        assertTrue(plural, "The Bad Seeds 2018" in plural)
        for (claim in listOf("1.2k", "3e2", "212")) assertFalse(plural, claim in plural)
        assertFalse("33" in spoken)
        assertFalse("👤" in spoken)
        for (claim in listOf("14 seeds", "Seeders:\u00a014", "14\u00a0seeders", "👤\u00a014")) {
            assertFalse(claim, "14" in com.vortx.android.ui.components.sourceRowSpokenLabel("Provider", claim, null))
        }
    }

    @Test fun aHashAlongsideAnNzbMarkerIsNotATorrentOnlySource() {
        assertNull(StreamRanking.badgeFacts(torrent.copy(usenetKnownHash = "a".repeat(32))).seeders)
        assertNull(StreamRanking.badgeFacts(torrent.copy(fileMustInclude = "episode")).seeders)
    }

    @Test fun theWholePackIsNotParsedWhileThePickerActionsAreBuilt() {
        val player = File("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt").readText()
        val sheet = player.substringAfter("ControlSheet.SOURCES ->").substringBefore("ControlSheet.SOURCE_AUDIO ->")
        assertFalse(sheet.contains("if (badges) choice.facts"))
        assertTrue(player.contains("itemsIndexed(options)"))
        assertTrue(sheet.contains("SourceBadgeList(tv = isTvPlayer)"))
        assertTrue(player.contains("val sourceChoices by remember("))
    }

    @Test fun allThreeListsMountBeforeArtAndOnlyEligibleStylesScheduleIt() {
        val root = File("src/main/kotlin/com/vortx/android/ui")
        val wrapper = File(root, "badges/SourceBadgeSettings.kt").readText()
            .substringAfter("fun SourceBadgeList(").substringBefore("fun SourceBadgeChooser(")
        assertTrue(wrapper.contains("!playbackPending && !session.blocked"))
        assertTrue(wrapper.contains("session.prefs.style != \"classic\" && session.isCurrent()"))
        assertTrue(wrapper.contains("remember(session.keys, styled) { mutableStateOf(false) }"))
        val steps = listOf("if (styled && !mounted)", "withFrameNanos", "mounted = true",
            "if (styled && mounted) rememberBadgeArt(", ") { content(styled) }")
        val order = steps.map(wrapper::indexOf)
        assertTrue(order.first() >= 0 && order.zipWithNext().all { (before, after) -> before < after })
        assertFalse(wrapper.contains("return"))
        assertTrue(File(root, "screens/DetailScreen.kt").readText()
            .contains("SourceBadgeList(tv = false, playbackPending = autoWatch || playback is Playback.Ready)"))
        assertTrue(File(root, "tv/TvSourceList.kt").readText()
            .contains("SourceBadgeList(tv = true, playbackPending = playbackPending)"))
    }

    @Test fun aSavedLayoutIsAvailableBeforeTheLegacyArtDelayOnAllThreeLists() {
        val wrapper = File("src/main/kotlin/com/vortx/android/ui/badges/SourceBadgeSettings.kt").readText()
            .substringAfter("fun SourceBadgeList(").substringBefore("fun SourceBadgeChooser(")
        val firstFrame = wrapper.substringBefore("withFrameNanos")
        assertTrue(firstFrame.contains("if (styled && session.localPack != null)"))
        assertTrue(firstFrame.contains("rememberBadgeArt(session.prefs, tv, session.localPack)"))
        assertTrue(firstFrame.contains("!playbackPending && !session.blocked"))
    }

    @Test fun malformedAndMissingEvidenceNeverTurnsIntoARealCount() {
        for (text in listOf("", "Seeders: 0", "Seeders: -7", "Seeders: 3.5", "Seeders: 1,500",
            "Seeders: 2e6", "👤 20k", "👤 3.5", "Seeders: 12 Seeders: 15", "Seeds 0 Peers 12")) {
            val facts = StreamRanking.rowFacts(torrent.copy(description = text))
            assertFalse(text, facts.factsLine.contains("seeder"))
        }
        assertEquals(0, StreamRanking.seedersForSort(torrent.copy(description = "Seeders: 0")))
        assertEquals(-1, StreamRanking.seedersForSort(torrent.copy(description = "Seeds 4 Peers 1")))
    }

    @Test fun exactCountsAndSpokenFactsAreSharedWithoutClampedNumbersOrPrivateFields() {
        val known = torrent.copy(id = "private-handle", addon = "private-provider",
            title = "private-title 1080p DV WEB-DL 👤 1402", description = null,
            requestHeaders = mapOf("X-Test" to "private-header"))
        val choice = playerSourceChoices(listOf(known), known).single()
        val facts = choice.facts
        assertSame(facts, choice.facts)
        assertEquals(StreamRanking.badgeFacts(known), facts)
        assertNull(facts.seeders)
        assertFalse("1,402 seeders" in facts.facts)
        val spoken = StreamRanking.spokenRowFacts(facts)
        assertTrue("Dolby Vision" in spoken)
        assertEquals(0, "1,402 seeders".toRegex().findAll(spoken).count())
        assertFalse("private-" in facts.toString() + spoken)
        assertEquals("1080p", StreamRanking.spokenRowFacts(facts.resolutionOnly()))
        assertEquals("", StreamRanking.spokenRowFacts(StreamRanking.badgeFacts(
            StreamSource("opaque", "private-provider", "private-title")).resolutionOnly()))
        for (bad in listOf("Seeds 1234567 Peers 8", "Seeders: 1000001", "👤 999999999999999999999999")) {
            val row = StreamRanking.badgeFacts(torrent.copy(description = bad))
            assertNull(row.seeders)
            assertFalse(row.factsLine.contains("seeder"))
        }
        assertNull(StreamRanking.badgeFacts(torrent.copy(description = "Seeders: 1000000")).seeders)
        assertFalse("1 seeder" in StreamRanking.badgeFacts(torrent.copy(description = "Seeds 1 Peers 8")).facts)
    }

    @Test fun playerAndDetailUseTheSameFactsWithoutAnExtraChooser() {
        val root = File("src/main/kotlin/com/vortx/android")
        fun source(name: String) = File(root, "$name.kt").readText()
        val player = source("player/PlayerChrome")
        val sheet = player.substringAfter("ControlSheet.SOURCES ->").substringBefore("ControlSheet.SOURCE_AUDIO ->")
        assertTrue(sheet.contains("choice.facts"))
        assertTrue(sheet.contains("onSwitchSource(choice.source)"))
        assertFalse(sheet.contains("SourceBadgeChooser"))
        assertTrue(player.contains("SourceFactBadges("))
        val chooser = source("ui/badges/SourceBadgeSettings").substringAfter("fun SourceBadgeChooser(")
            .substringBefore("private fun BadgePanel(")
        assertTrue(chooser.contains("SourceFactBadges("))
        assertFalse(chooser.contains("ATMOS 7.1"))
        assertFalse(chooser.contains("remember(session.keys, previewFacts)"))
        assertTrue(chooser.contains("session.isCurrent()"))
        for (file in listOf("ui/screens/DetailScreen", "ui/tv/TvSourceList")) {
            val rows = source(file)
            assertTrue(rows.contains("previewFacts ="))
            assertFalse(rows.contains("StreamRanking.displaySeeders("))
        }
    }

    @Test fun threeProvidersKeepAllTheirSourceObjectsAndOneSelectedRow() {
        val rows = List(243) { torrent.copy(id = "row-$it", addon = "Provider ${it % 3}") }
        val selected = rows[127]
        repeat(20) {
            val unopened = playerSourceChoices(rows, selected)
            assertSame(selected, unopened.single { it.selected }.source)
            rows.forEachIndexed { index, source -> assertSame(source, unopened[index].source) }
        }
        val choices = playerSourceChoices(rows, selected)
        assertEquals(rows.size, choices.size)
        rows.forEachIndexed { i, row -> assertSame(row, choices[i].source) }
        assertSame(selected, choices.single { it.selected }.source)
        choices.forEach { assertNull(it.facts.seeders) }
        assertSame(selected, choices.single { it.selected }.source)
        val next = selected.copy(description = "Seeders: 87")
        assertNull(playerSourceChoices(listOf(next), next).single().facts.seeders)
        assertNull(choices[127].facts.seeders)
    }
}
