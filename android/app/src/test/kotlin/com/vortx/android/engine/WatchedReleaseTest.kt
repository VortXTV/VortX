package com.vortx.android.engine

import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.usenet.UsenetReleaseMemory
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import org.junit.Assert.*
import org.junit.Test
import kotlin.random.Random

class WatchedReleaseTest {
    private val watched = StreamSource("v1", "Same name", "Show S01E01 1080p WEB-DL English",
        url = "https://cdn.invalid/1", bingeGroup = "cut-A", nativePlaybackToken = "1", sourceInstallation = SourceInstallation())
    private val next = watched.copy(id = "v2", title = "Show S01E02 1080p WEB-DL English",
        url = "https://cdn.invalid/2", nativePlaybackToken = "2")
    private val group = StreamGroup(watched.addon, listOf(next), "https://source.invalid/one")
    private val other = group.copy(base = "https://source.invalid/two",
        streams = listOf(next.copy(title = "Show S01E02 2160p WEB-DL English", nativePlaybackToken = "foreign", sourceInstallation = SourceInstallation())))
    private val proof = requireNotNull(WatchedRelease.capture(watched,
        Playable(watched.url!!, "First", watchPartyVideoId = "1"), 1080, "en", 2L))

    private fun ranked(groups: List<StreamGroup>): List<StreamSource> =
        StreamRanking.rankedCandidates(proof.eligible(groups, false, 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false },
            continuity = StreamRanking.signature(watched), binge = watched.bingeGroup,
            prefs = SourcePrefsSnapshot.DEFAULT, automaticBinge = true)

    @Test fun automaticRankingMustRemoveIneligibleRowsBeforeHandleDeduplication() {
        val differentCut = next.copy(id = "alternate", bingeGroup = "different", nativePlaybackToken = "other")
        repeat(100) { seed ->
            val good = group.copy(streams = listOf(next, differentCut).shuffled(Random(seed)))
            assertEquals(listOf(next), ranked(listOf(other, good).shuffled(Random(seed))))
        }
    }

    @Test fun aMissingReleaseNeedsAChoiceEvenWhenTheFallbackScoresHigher() {
        assertTrue(ranked(listOf(other)).isEmpty())
        for (bad in listOf(next.copy(bingeGroup = null), next.copy(bingeGroup = " "),
            next.copy(title = "Show S01E02 1080p WEB-DL French"), next.copy(title = "Show S01E02 1080p"),
            next.copy(title = "Show S01E02 English"), next.copy(title = "Show S01E02 720p WEB-DL English"),
            next.copy(title = "Show S01E02 1080p WEB-DL English uncached"), next.copy(nativePlaybackToken = null))) {
            assertTrue(ranked(listOf(group.copy(streams = listOf(bad)))).isEmpty())
        }
    }

    @Test fun aManualListCapCannotHideTheOnlyAdmittedSibling() {
        val rows = List(80) { index -> other.streams.single().copy(
            id = if (index == 0) next.id else "foreign-$index", nativePlaybackToken = "other-$index") }
        val groups = listOf(other.copy(streams = rows), group)
        val manual = StreamRanking.rankedCandidates(groups, continuity = null, prefs = SourcePrefsSnapshot.DEFAULT).take(20)
        assertFalse(next in manual)
        assertEquals(listOf(next), ranked(groups))
        assertTrue(ranked(groups + group).isEmpty())
    }

    @Test fun aRepeatedFileOrAmbiguousCutCannotWinByRowOrder() {
        assertTrue(ranked(listOf(group.copy(streams = listOf(next, next.copy(fileIdx = 2))))).isEmpty())
        assertTrue(ranked(listOf(group, group)).isEmpty())
        assertTrue(ranked(listOf(group.copy(streams = listOf(next, next.copy(id = "other", url = "https://cdn.invalid/other",
            nativePlaybackToken = "unknown-cut"))))).isEmpty())
    }
}
