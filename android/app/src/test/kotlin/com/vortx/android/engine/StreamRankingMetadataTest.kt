package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import org.json.JSONArray
import org.json.JSONObject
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

    @Test fun wrappedCountsAndSizesRemainMeasurementsWithinOneField() {
        val wraps = listOf("Seeders:\n2160", "👤\n2160", "👤️:\r\n2160", "Seeds:\n2160")
        for (label in wraps) {
            val item = row("720p 200 MB $label")
            assertEquals(label, 2160, StreamRanking.seedersForSort(item))
            assertEquals(label, "720p", StreamRanking.qualityLabel(item))
            assertTrue(label, StreamRanking.passesUserFilters(item, strict))
            assertEquals(0, StreamRanking.continuityBonus(item, "2160p"))
        }
        val item = row("720p 2160\nMB")
        assertEquals(2160.0 / 1024, StreamRanking.sizeForSort(item), 0.0)
        assertEquals("720p", StreamRanking.qualityLabel(item))
    }

    @Test fun pairedSwarmCountsAreNotBareQualityLabels() {
        assertEquals(720, StreamRanking.knownResolution(row("720p 2160 seeders 7 peers")))
        assertEquals(720, StreamRanking.knownResolution(row("720p 7 seeders 2160 peers")))
        assertEquals(1080, StreamRanking.knownResolution(row("1080 Seeders: 2160")))
        assertEquals(1080, StreamRanking.knownResolution(row("1080 Seeds 2160 | Peers 7")))
    }

    @Test fun independentAddOnFieldsCannotCompleteAnUnfinishedMeasurement() {
        val streamRows = JSONArray()
            .put(JSONObject().put("name", "Peers").put("description", "1080").put("infoHash", "a".repeat(40)))
            .put(JSONObject().put("name", "Series").put("title", "Seeders:").put("infoHash", "b".repeat(40))
                .put("behaviorHints", JSONObject().put("filename", "2160.mkv")))
        val entry = JSONObject().put("request", JSONObject().put("base", "https://fixture.invalid/manifest.json"))
            .put("content", JSONObject().put("type", "Ready").put("content", streamRows))
        val data = JSONObject().put("streams", JSONArray().put(entry)).toString()
        val parsed = EngineState.parseStreamGroups(data).single().streams
        val separate = listOf(
            parsed[0] to 1080,
            parsed[1] to 2160,
            row("👤").copy(quality = "2160") to 2160,
            row("Seeders:").copy(quality = "1080") to 1080,
            row("MB").copy(title = "1080") to 1080,
            row("MB").copy(title = "1080.mkv") to 1080,
            row("Seeders: {count}").copy(quality = "1080") to 1080,
            row("Seeders:").copy(quality = "{value}", filename = "2160.mkv") to 2160,
        )
        for ((item, height) in separate) {
            val expected = if (height == 2160) 4000 else height
            assertEquals(item.title, expected, StreamRanking.knownResolution(item))
            assertEquals(expected, StreamRanking.resolutionRank(item))
            assertEquals(if (height == 2160) "4K" else "1080p", StreamRanking.qualityLabel(item))
            assertTrue(StreamRanking.comparisonTokens(item).first.startsWith("${height}p"))
            assertEquals(800, StreamRanking.continuityBonus(row("${height}p"), StreamRanking.signature(item)))
            assertEquals(-1, StreamRanking.seedersForSort(item))
            assertEquals(0.0, StreamRanking.sizeForSort(item), 0.0)
        }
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

    @Test fun fastRejectionsKeepDelimiterAndPatternSemantics() {
        val patterns = listOf("", "av1", "ts", "4k|uhd", "5.1", "dd", "t[s]", """h[ ._-]?cam""", "中文")
        val texts = listOf("av11 av1", "av1dts", "4k", "uhd", "5x1", "h-cam", "日ts", "dts_ts", "中文", "sdd", "")
        for (pattern in patterns) {
            val expected = Regex("(?<![a-z0-9])(?:$pattern)(?![a-z0-9])")
            for (text in texts) {
                assertEquals("$pattern in $text", expected.containsMatchIn(text), StreamRanking.boundedMatch(text, pattern))
            }
        }
    }

    @Test fun sameHandleCanChangeFromProviderNoticeToPlayableAndBack() {
        val notice = row("Stream Statistics")
        val video = notice.copy(description = "1080p DD 1.5 GiB")
        val diagnostic = video.copy(filename = "No Streams Found")
        repeat(2) {
            assertTrue(StreamRanking.isNonVideo(notice))
            assertFalse(StreamRanking.isNonVideo(video))
            assertTrue(StreamRanking.isNonVideo(diagnostic))
            assertFalse(StreamRanking.isNonVideo(video))
        }
    }

    @Test fun cacheAndLanguageHintsStillRequireTheirOriginalContext() {
        assertFalse(StreamRanking.isCachedSource(row("preCached title 2023 WEB-DL [AD download]")))
        assertFalse(StreamRanking.isCachedSource(row("Cached title 2023 WEB-DL")))
        assertTrue(StreamRanking.isCachedSource(row("2023 WEB-DL cached")))
        assertTrue(StreamRanking.isCachedSource(row("2023 WEB-DL instant RD")))
        assertTrue(StreamRanking.isCachedSource(row("2023 WEB-DL [putio+]")))
        assertEquals(listOf("ja", "zh"), StreamRanking.languageCodesAdvertised("日本語_中文"))
        assertEquals(listOf("ja"), StreamRanking.languageCodesAdvertised("日本語 x中文"))
    }

    @Test fun postingToolsAreNotNewReleaseTeams() {
        fun file(ending: String) = "Fargo.S03E06.1080p.WEB-DL.DDP5.1.H.264-$ending.mkv"
        val original = StreamRanking.mediaFileTags(file("FLUX"))
        assertEquals("flux", original.team)
        for (suffix in listOf("-postbot", "-xPost", "-Obfuscated", "[TGx]", "[eztv.re]", "-postbot [TGx]")) {
            val source = row("1080p").copy(filename = file("FLUX$suffix"))
            assertEquals(suffix, original, StreamRanking.episodeFile(source))
            assertEquals(file("FLUX$suffix"), source.filename)
            assertEquals("ntb", StreamRanking.mediaFileTags(file("NTb$suffix")).team)
        }
        for (bad in listOf("FLUX-NewTeam", "FLUX[E07]", "FLUX[Sample]", "FLUX-xpost-Trailer", "FLUX[EztvXre]"))
            assertNull(bad, StreamRanking.mediaFileTags(file(bad)).team)
    }

    @Test fun episodeSizeAndCacheEvidenceUseOnlyUnambiguousClaims() {
        assertEquals(90_000_000L, StreamRanking.episodeSizeBytes(row("1080p • 90 MB")))
        assertEquals(1_610_612_736L, StreamRanking.episodeSizeBytes(row("1.5 GiB • 1.50 GiB")))
        assertEquals(500L, StreamRanking.episodeSizeBytes(row("1.5 GB").copy(videoSize = 500L)))
        for (label in listOf("1.5 GB • 90 MB", "1.5 to 3 GB", "2 MB/s", "720p 1200 Mbps", "0 MB",
            "1 GB - 3 GB", "100000000000 GiB", "no size"))
            assertNull(label, StreamRanking.episodeSizeBytes(row(label)))
        val direct = row("1080p").copy(isTorrent = false, infoHash = null, url = "https://media.invalid/file")
        assertTrue(StreamRanking.isCachedSource(direct))
        assertFalse(StreamRanking.hasCachedBadge(direct))
        assertTrue(StreamRanking.hasCachedBadge(direct.copy(title = "[RD+] 1080p")))
        assertFalse(StreamRanking.hasCachedBadge(direct.copy(title = "[RD+] [RD download] 1080p")))
    }
}
