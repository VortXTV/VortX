package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import org.junit.Assert.*
import org.junit.Test

class StreamRankingMetadataTest {
    private val prefs = SourcePrefsSnapshot.DEFAULT
    private val strict = prefs.copy(safetyMode = "strict")
    private fun row(facts: String) = StreamSource(
        id = "item", title = "Ordinary add-on", description = facts, addon = "Fixture",
        infoHash = "a".repeat(40), isTorrent = true,
    )

    @Test fun ordinaryProviderLabelsIgnoreMeasurementsButKeepGenuineBareHeights() {
        for ((facts, label, height) in listOf(
            Triple("720p 2.50 GB 👤 2160", "720p", 720),
            Triple("4K 2.50 GB 👤 720", "4K", 4000),
            Triple("480p 200 MB 👤 1080", "480p", 480),
            Triple("720p 200 MB 👤 12160", "720p", 720),
            Triple("Seeders: 2160 720p", "720p", 720),
            Triple("540p 👤️: 1440", "540p", 540),
            Triple("720p Seeds 2160 | Peers 8", "720p", 720),
            Triple("Film.1080.BluRay 720 MiB", "1080p", 1080),
            Triple("UHD.BluRay.1080p.Remux", "1080p", 1080),
            Triple("Film 2160 12 GiB", "4K", 4000),
            Triple("Season 1 576 1.720 GB", "576p", 576),
        )) {
            val source = row(facts)
            assertEquals(facts, label, StreamRanking.qualityLabel(source))
            assertEquals(facts, height, StreamRanking.resolutionRank(source))
            assertEquals(facts, height, StreamRanking.knownResolution(source))
            assertTrue(facts, StreamRanking.passesUserFilters(source, strict))
        }
    }

    @Test fun aMeasurementAloneDoesNotBecomeAVideoHeight() {
        for (facts in listOf("720 MB", "1080.00 GB", "2160.5 GiB", "1.720 MiB", "480\u00a0MB",
            "Seeders: 1440", "Seeds: 576", "👤 2160", "Seeders: 12160", "Seeds 1080 / Leechers 2")) {
            val source = row(facts)
            assertNull(facts, StreamRanking.knownResolution(source))
            assertEquals(facts, "Other", StreamRanking.qualityLabel(source))
            assertEquals(facts, 100, StreamRanking.resolutionRank(source))
            assertFalse(facts, StreamRanking.passesUserFilters(source, prefs.copy(hideUnknownResolution = true)))
        }
    }

    @Test fun strictGuardAndResolutionCapUseTheReleaseHeight() {
        val movie = row("720p 200 MB Seeders: 2160")
        assertTrue(StreamRanking.passesUserFilters(movie, strict.copy(maxResolution = 720)))
        assertFalse(StreamRanking.meetsQualityFloor(movie, 1080))
        assertTrue(StreamRanking.passesUserFilters(row("480p 200 MB 👤 12160"), strict))
        assertFalse(StreamRanking.passesUserFilters(row("2160p 200 MB"), strict))
        assertFalse(StreamRanking.passesUserFilters(row("1080p 200 MB"), strict))
        assertEquals("Other", StreamRanking.qualityLabel(row("2160p 200 MB")))
    }

    @Test fun episodeContinuityDoesNotFollowASizeOrCountInEitherDirection() {
        val source = row("720p 2.50 GB 👤 2160")
        assertEquals(0, StreamRanking.continuityBonus(source, "2160p"))
        assertEquals(800, StreamRanking.continuityBonus(row("720p"), StreamRanking.signature(source)))
        assertEquals(0, StreamRanking.continuityBonus(row("1080p"), "1080.00 GB"))
        assertEquals(800, StreamRanking.continuityBonus(row("Show.1080.WEB"), "1080p"))
    }

    @Test fun av1PenaltyUsesTheVideoRatherThanTheSwarmSize() {
        fun score(facts: String) = StreamRanking.score(row(facts), prefs)
        assertEquals(score("720p AV1 👤 2159"), score("720p AV1 👤 2160"))
        assertEquals(score("720p AV1 👤 12159"), score("720p AV1 👤 12160"))
        assertEquals(1500, score("2160p") - score("2160p AV1"))
        assertEquals(150, score("720p") - score("720p AV1"))
    }

    @Test fun explicitDimensionsStillTriggerExisting4KPlaybackAndSmallFileGuards() {
        val uhd = row("Film.3840x2160.HEVC")
        val av1 = row("Film.3840x2160.HEVC.AV1")
        assertEquals(1500, StreamRanking.score(uhd, prefs) - StreamRanking.score(av1, prefs))
        assertFalse(StreamRanking.passesUserFilters(row("Film.3840x2160.HEVC 200 MB"), strict))
    }

    @Test fun countsAfterTheNumberDoNotHideTheBareTagBeforeALabel() {
        assertEquals(720, StreamRanking.knownResolution(row("Movie 720p 2160 seeders")))
        assertEquals(1080, StreamRanking.knownResolution(row("Movie 1080 Seeders: 2160")))
        assertEquals(1080, StreamRanking.knownResolution(row("Movie 1080 Seeds 2160 | Peers 7")))
        assertEquals(720, StreamRanking.knownResolution(row("Movie 720p Seeds 42 | Peers 2160")))
        assertEquals(720, StreamRanking.knownResolution(row("Movie 720p Peers: 2160")))
    }

    @Test fun actualSizeAndSeedersStillSortAndScore() {
        val source = row("720p 2.50 GB 👤 2160")
        assertEquals(2.5, StreamRanking.sizeForSort(source), 0.0)
        assertEquals(2160, StreamRanking.seedersForSort(source))
        assertEquals(180, StreamRanking.score(source, prefs) - StreamRanking.score(row("720p 2.50 GB"), prefs))
        assertEquals(12, StreamRanking.score(row("720p 80.00 GB"), prefs) - StreamRanking.score(row("720p"), prefs))
        assertFalse(StreamRanking.passesUserFilters(source, prefs.copy(maxFileSizeGB = 1.0)))
        val displayOnly = row("Seeds 2160 | Peers 2")
        assertEquals(2160, StreamRanking.displaySeeders(displayOnly))
        assertEquals(-1, StreamRanking.seedersForSort(displayOnly))
    }
}
