package com.vortx.android.engine

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import java.io.File
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SourceReleaseEvidenceTest {
    private val defaults = SourcePrefsSnapshot.DEFAULT
    private fun row(id: String, title: String) =
        StreamSource(id, "Fixture", title, url = "https://media.invalid/$id.mp4")

    @Test fun sharedReleaseEvidenceDrivesDisplayFiltersAndActualSelectionInEitherOrder() {
        val path = generateSequence(File(checkNotNull(System.getProperty("user.dir")))) { it.parentFile }
            .map { File(it, "test/fixtures/source-release-evidence-v1.json") }.first(File::isFile)
        val fixture = JSONObject(path.readText())
        assertEquals(1, fixture.getInt("schemaVersion"))
        val cases = fixture.getJSONArray("cases")
        assertTrue(cases.length() > 0)
        val failures = mutableListOf<String>()
        for (index in 0 until cases.length()) {
            val case = cases.getJSONObject(index)
            val name = case.getString("id")
            fun checkFact(field: String, expected: Any?, actual: Any?) {
                if (actual != expected) failures += "$name $field expected $expected but got $actual"
            }
            fun ids(field: String) = case.getJSONArray(field).let { a -> List(a.length()) { a.getString(it) } }
            val prefs = when (case.getString("filter")) {
                "all" -> defaults
                "known" -> defaults.copy(hideUnknownResolution = true)
                "min1080" -> defaults.copy(minResolution = 1080)
                "hdrOnly" -> defaults.copy(hdrOnly = true)
                else -> error("Unknown filter in $name")
            }
            val rows = listOf("a", "b").map { id ->
                val facts = case.getJSONObject(id)
                val row = row(id, facts.getString("text"))
                val tags = StreamRanking.flavorTags(row)
                checkFact("$id quality", facts.getString("quality"), StreamRanking.qualityLabel(row))
                checkFact("$id tier", facts.getInt("tier"), StreamRanking.resolutionTierStep(StreamRanking.resolutionRank(row)))
                checkFact("$id source", facts.getString("source"), tags.firstOrNull { it in setOf("Remux", "BluRay", "WEB") }.orEmpty())
                checkFact("$id DV", facts.getBoolean("dv"), "DV" in tags)
                checkFact("$id HEVC", facts.getBoolean("hevc"), "HEVC" in tags)
                for (grades in listOf(false, true)) {
                    val tokens = StreamRanking.comparisonTokens(row, grades).first.split(' ')
                    val quality = facts.getString("quality")
                    checkFact("$id projection ($grades)", if (quality == "4K") "2160p" else quality, tokens.first())
                    val source = tokens.firstOrNull { it in setOf("Remux", "BluRay", "WEB-DL", "WebRip") }
                    checkFact("$id class ($grades)", facts.getString("source"),
                        if (source == "WEB-DL" || source == "WebRip") "WEB" else source.orEmpty())
                    checkFact("$id DV ($grades)", facts.getBoolean("dv"), "DV" in tokens)
                    checkFact("$id HEVC ($grades)", facts.getBoolean("hevc"), "HEVC" in tokens)
                }
                row
            }
            fun verify(input: List<StreamSource>, order: String, best: String) {
                val groups = listOf(StreamGroup("Fixture", input))
                val eligible = StreamRanking.applyUserFilters(groups, prefs).flatMap { it.streams }
                checkFact("$order eligible", ids("eligible").toSet(), eligible.map { it.id }.toSet())
                val ranked = StreamRanking.rankedGroups(groups, prefs).flatMap { it.streams }
                checkFact(order, ids(order), ranked.map { it.id })
                checkFact("$order flat", ids(order), StreamRanking.rankedFlat(groups, prefs).map { it.id })
                val chosen = StreamRanking.best(groups, prefs)
                checkFact(best, case.getString(best), chosen?.id)
                if (chosen != null) assertSame(name, input.single { it.id == chosen.id }, chosen)
            }
            verify(rows, "order", "best")
            verify(rows.asReversed(), "reverseOrder", "reverseBest")
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    @Test fun providerDimensionsAndRangesStayConsistentInPickerAndComparisonLabels() {
        for ((text, label) in listOf(
            "UHD 720 × 576 Blu.Ray" to "576p · BluRay",
            "AMZN.WEB.2560x1440" to "1440p · WEB",
            "The.Web.2026.1080p.HDTV" to "1080p",
            "1080p WEB 1.8 GiB" to "1080p · WEB",
            "Film.1080p.WEB 760MB" to "1080p · WEB",
            "1080p WEB · 2 GB" to "1080p · WEB",
            "Film.1080p.WEB.mkv" to "1080p · WEB",
            "720p.WEB.AAC-ÉCLAT\n1.9 GB" to "720p · WEB",
            "1080p WEB 4 GB English" to "1080p · WEB",
            "1080p GB Web" to "1080p",
            "1080p 760MB WEB.mkv" to "1080p · WEB",
            "1080p.WEB.DDP5.1.H.264-NIMBUS.mkv" to "1080p · WEB",
            "720p.WEB.AAC2.0.x264-GROUP.mkv" to "720p · WEB",
            "1080p.WEB.H.264" to "1080p · WEB",
            "Film.1080p.WEB.mkv\n💾 1.9 GB" to "1080p · WEB",
            "1080p The Web 1.8 GiB" to "1080p",
            "1080p Web of Lies" to "1080p",
            "1080p WEB 2 GB/s" to "1080p",
            "Show_1080p_DV_WEBRip" to "1080p · DV · WEB",
            "540p BluRay Remux" to "540p · Remux",
        )) {
            val item = row("a", text)
            assertEquals(text, label, StreamRanking.watchLabel(item))
            assertEquals(text, label.substringBefore(" · "), StreamRanking.comparisonTokens(item).first.substringBefore(" "))
            val source = label.substringAfterLast(" · ", "")
            assertEquals(text, source, StreamRanking.releaseFlavor(item))
            val variants = StreamRanking.variantOptions(listOf(StreamGroup("Fixture", listOf(item))),
                label.substringBefore(" · ").takeIf { it == "1080p" || it == "720p" } ?: "Others")
            assertEquals(text, source == "WEB", "WEB" in variants.single().first)
        }
    }

    @Test fun hdrOnlyUsesVideoClaimsAndDoesNotConfuseProfileOrTitleWordsForFormats() {
        val hdr = defaults.copy(hdrOnly = true)
        for (text in listOf("DV", "DoVi", "Dolby.Vision", "DVHDR", "DV_P8", "HDR10+", "HLG"))
            assertTrue(text, StreamRanking.passesUserFilters(row("a", "Film_1080p_$text"), hdr))
        for (text in listOf("DVB", "DVD", "P5", "P8", "TheHDRoom", "HDRip", "{DV}"))
            assertFalse(text, StreamRanking.passesUserFilters(row("a", "Film_1080p_$text"), hdr))
    }

    @Test fun aNegatedDolbyVisionClaimIsNotVideoEvidence() {
        val sdr = row("b", "Film.1080p.SDR")
        for (text in listOf("Film.1080p.SDR.No.DV", "1080p No DV", "1080p_No_DoVi", "1080p No-Dolby-Vision")) {
            val item = row("a", text)
            assertFalse(text, StreamRanking.isDolbyVisionDisplay(text))
            assertFalse(text, StreamRanking.isDolbyVision(item))
            assertFalse(text, "DV" in StreamRanking.flavorTags(item))
            assertFalse(text, StreamRanking.passesUserFilters(item, defaults.copy(hdrOnly = true)))
            assertEquals(text, StreamRanking.score(sdr, defaults), StreamRanking.score(item, defaults))
            for (grades in listOf(true, false)) assertEquals(text, "1080p", StreamRanking.comparisonTokens(item, grades).first)
        }
    }

    @Test fun onlyPositiveRangeEvidenceCanWinTheFilterScoreOrContinuityBonus() {
        val hdrOnly = defaults.copy(hdrOnly = true)
        val hdr = row("b", "Film.1080p.HDR")
        val baseline = StreamRanking.score(row("c", "Film.1080p.SDR"), defaults)
        for (claim in listOf("No.HLG", "No.DVHDR", "No.DoVi", "No.HDR", "No-HDR10", "Without HDR10+",
            "Not_HDR10P", "Non.Dolby.Vision", "HDRip", "TheHDRoom", "P5", "P8")) {
            val item = row("a", "Film.1080p.SDR.$claim")
            assertFalse(claim, StreamRanking.passesUserFilters(item, hdrOnly))
            assertEquals(claim, "1080p", StreamRanking.watchLabel(item))
            assertEquals(claim, baseline, StreamRanking.score(item, defaults))
            assertEquals(claim, 800, StreamRanking.continuityBonus(item, StreamRanking.signature(hdr)))
            assertEquals(claim, 800, StreamRanking.continuityBonus(hdr, StreamRanking.signature(item)))
            for (grades in listOf(true, false)) assertEquals(claim, "1080p", StreamRanking.comparisonTokens(item, grades).first)
        }
    }

    @Test fun negationsLeaveIndependentRangeEvidenceAndScoreWeightsIntact() {
        val baseline = StreamRanking.score(row("a", "Film.1080p.SDR"), defaults)
        for ((claim, points) in listOf("No.DV.HDR10" to 18, "No.HDR.DV" to 45, "No.DoVi.HLG" to 18,
            "HDR10+.Without.DV" to 24, "DVHDR" to 45, "DoVi" to 45)) {
            val item = row("b", "Film.1080p.$claim")
            assertTrue(claim, StreamRanking.passesUserFilters(item, defaults.copy(hdrOnly = true)))
            assertEquals(claim, baseline + points, StreamRanking.score(item, defaults))
            assertEquals(claim, 1100, StreamRanking.continuityBonus(item, "1080p hdr"))
            assertEquals(claim, 1100, StreamRanking.continuityBonus(row("c", "1080p HDR"), StreamRanking.signature(item)))
        }
    }

    @Test fun bothSidesOfContinuityMustHaveARealRangeTag() {
        val previous = row("a", "Film.1080p.No.DoVi")
        val current = row("b", "Film.1080p.HDR")
        assertEquals(800, StreamRanking.continuityBonus(current, StreamRanking.signature(previous)))
        assertEquals(800, StreamRanking.continuityBonus(previous, StreamRanking.signature(current)))
    }

    @Test fun webTitleWordsNeedTechnicalEvidence() {
        for (text in listOf("The Web 2024 1080p", "1080p The.Web", "Web.2024", "private 1080p Web 2160 seeds")) {
            val item = row("a", text)
            assertEquals(text, "", StreamRanking.releaseFlavor(item))
            assertFalse(text, "WEB" in StreamRanking.flavorTags(item))
            assertFalse(text, "WEB-DL" in StreamRanking.comparisonTokens(item, true).first)
        }
        for (text in listOf("Web", "1080p WEB", "1080p.web", "AMZN.WEB", "AMZN.WEB.x264")) {
            val item = row("a", text)
            assertEquals(text, "WEB", StreamRanking.releaseFlavor(item))
            assertTrue(text, "WEB-DL" in StreamRanking.comparisonTokens(item, true).first)
        }
    }

    @Test fun matchingReleaseCreditDoesNotFollowAWordInTheSeriesTitle() {
        val current = StreamRanking.signature(row("a", "The Web S01E01 1080p AMZN.WEB"))
        assertEquals(800, StreamRanking.continuityBonus(row("b", "The Web S01E02 1080p HDTV"), current))
        assertEquals(1100, StreamRanking.continuityBonus(row("b", "The Web S01E02 1080p WEB-DL"), current))
        assertEquals(1100, StreamRanking.continuityBonus(row("b", "S01E02 1920x1080 WebRip"), current))
        assertEquals(1300, StreamRanking.continuityBonus(row("b", "S01E02 1080p Remux"), "1080p remux"))
    }

    @Test fun automaticSelectionKeepsARealReadyCopyAheadOfAnExplicitlyUnavailableLink() {
        val ready = row("a", "1080p 👤\uFE0F: 480")
        assertEquals("1080p", StreamRanking.qualityLabel(ready))
        val unavailable = row("b", "2160p {uncached}")
        val instantOnly = defaults.copy(instantOnly = true)
        for (rows in listOf(listOf(ready, unavailable), listOf(unavailable, ready))) {
            val groups = listOf(StreamGroup("Fixture", rows))
            assertSame(ready, StreamRanking.best(groups, defaults))
            assertSame(ready, StreamRanking.rankedGroups(groups, defaults).single().streams.first())
            assertEquals(listOf(ready), StreamRanking.applyUserFilters(groups, instantOnly).single().streams)
        }
        for (grades in listOf(true, false)) {
            assertEquals("1080p" to true, StreamRanking.comparisonTokens(ready, grades))
            assertEquals("2160p" to false, StreamRanking.comparisonTokens(unavailable, grades))
        }
        val template = row("c", "720p {2160p} {cached}").copy(url = null, infoHash = "a".repeat(40), isTorrent = true)
        assertFalse(StreamRanking.isCachedSource(template))
        assertEquals("720p", StreamRanking.qualityLabel(template))
    }

    @Test fun countsNextToFileSizesAndWidthsAreNotResolutionClaims() {
        for (text in listOf("540 seeds 576 MB", "540 seeders 234.5 MiB", "720 × 404", "2160 x 960", "2160 x960", "2160 ×960")) {
            val item = row("a", text)
            assertNull(text, StreamRanking.knownResolution(item))
            assertEquals(text, "Other", StreamRanking.comparisonTokens(item, grades = true).first)
        }
        assertEquals("1080p", StreamRanking.qualityLabel(row("b", "1080 Seeds 2160 | Peers 7")))
        assertEquals("720p", StreamRanking.qualityLabel(row("b", "720 x264")))
        assertEquals("1080p", StreamRanking.qualityLabel(row("b", "1080 x265")))
    }

    @Test fun compactAndWordedVideoHeightsShareTheSamePenaltyAndExplicitOrderPolicy() {
        fun score(text: String) = StreamRanking.score(row("a", text), defaults)
        assertEquals(score("1080p AV1"), score("UHD 1920x1080 AV1"))
        assertEquals(score("4K AV1"), score("3840x2160 AV1"))
        val strict = defaults.copy(safetyMode = "strict")
        assertTrue(StreamRanking.passesUserFilters(row("a", "UHD 1920x1080 1 GB"), strict))
        assertFalse(StreamRanking.passesUserFilters(row("a", "3840x2160 1 GB"), strict))
        val rows = listOf(row("a", "UHD.720x480"), row("b", "2560x1440"))
        val groups = listOf(StreamGroup("Fixture", rows))
        val manual = defaults.copy(useAddonOrder = true)
        assertEquals(rows, StreamRanking.rankedGroups(groups, manual).single().streams)
        assertSame(rows.first(), StreamRanking.best(groups, manual))
    }
}
