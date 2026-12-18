package com.vortx.android.skip

import com.vortx.android.skip.SegmentCandidate.Source
import com.vortx.android.skip.SkipSegment.Kind
import org.junit.Assert.*
import org.junit.Test

class PlayerChapterSkipTest {
    private fun chapters(intro: Double, scene: Double) = listOf(
        MpvChapter("Main", scene), MpvChapter("Previously", 0.0), MpvChapter("OP", intro),
        MpvChapter("ED", 1290.0), MpvChapter("Preview", 1385.0),
    )

    @Test fun onlyKnownStoryEndsAreClampedAndExactReleasesNeedPositiveEvidence() {
        fun boundary(end: Double?) =
            SegmentResolver.timeline(listOf(SegmentCandidate.story(94.0, end, Source.CROWD_API)), 100.0).protectedUntil
        assertEquals(100.0, boundary(101.0), 0.0)
        assertEquals(Double.POSITIVE_INFINITY, boundary(null), 0.0)
        for (score in listOf(-0.1, 0.0, 0.01)) {
            val cue = SegmentCandidate(Kind.INTRO, 1.0, 25.0, Source.CROWD_API, score, releaseMatched = true)
            assertEquals(score <= 0, SegmentResolver.resolve(listOf(cue), 100.0).single().manualOnly)
        }
    }

    @Test fun onlyStoryStemsAcceptASingleIndexFromOneThroughNinetyNine() {
        fun candidates(label: String) = SkipSegments.chapterCandidates(listOf(MpvChapter(label, 85.0)), 100.0)
        for (label in listOf("Mid-Credit", "Mid-Credit 2", "Post-Credits Scene 1", "Stinger 99", "彩蛋 9")) {
            assertNull(label, candidates(label).single().kind)
        }
        for (label in listOf("Stinger 0", "Stinger 01", "Stinger 100", "Stinger1", "Stinger 4 2",
            "Post credits scene of the year", "Ending 2", "Preview 3", "Intro 1", "Main 99")) {
            assertTrue(label, candidates(label).isEmpty())
        }
    }

    @Test fun timingComesFromTheMountedEpisodeEvenWithoutAnOnlineMatch() {
        for ((intro, scene) in listOf(25.5 to 115.5, 148.0 to 227.0)) {
            val segments = SegmentResolver.resolve(emptyList(), 1400.0, chapters(intro, scene))
            assertEquals(listOf(
                SkipSegment(Kind.RECAP, 0.0, intro), SkipSegment(Kind.INTRO, intro, scene),
                SkipSegment(Kind.CREDITS, 1290.0, 1385.0), SkipSegment(Kind.PREVIEW, 1385.0, 1400.0),
            ), segments)
        }
        assertTrue(SegmentResolver.resolve(emptyList(), 1400.0, emptyList()).isEmpty())
    }

    @Test fun verifiedBoundariesRetainPrecedenceAndDoNotEnableAutomaticServerSeeks() {
        val file = chapters(25.0, 115.0)
        val server = SegmentCandidate(Kind.INTRO, 24.0, 120.0, Source.SERVER, 0.9)
        val segments = SegmentResolver.resolve(listOf(server), 1400.0, file)
        assertEquals(SkipSegment(Kind.INTRO, 24.0, 120.0, serverPrompt = true), segments.first())
        assertEquals(0.0, segments.first().automaticDelaySeconds(5), 0.0)
        val manual = server.copy(end = 122.0, source = Source.MANUAL)
        assertEquals(122.0, SegmentResolver.resolve(listOf(server, manual), 1400.0, file).first().end, 0.0)
    }

    @Test fun titleEstimateCannotEraseTheRecapAndIntroBoundaryOfTheCurrentCut() {
        val split = SkipSegments.chapterCandidates(chapters(40.0, 120.0), 1400.0)
        val across = SegmentCandidate(Kind.INTRO, 0.0, 90.0, Source.CROWD_API, 0.95)
        for (candidates in listOf(split + across, listOf(across) + split)) {
            assertEquals(listOf(SkipSegment(Kind.RECAP, 0.0, 40.0), SkipSegment(Kind.INTRO, 40.0, 120.0)),
                SegmentResolver.resolve(candidates, 1400.0).take(2))
        }
        val otherCut = across.copy(start = 180.0, end = 260.0)
        assertEquals(1, SegmentResolver.resolve(split + otherCut, 1400.0).count { it.kind == Kind.INTRO })
        assertEquals(125.0,
            SegmentResolver.resolve(split + across.copy(start = 40.0, end = 125.0, releaseMatched = true), 1400.0)[1].end, 0.0)
    }

    @Test fun chapterNamesDoNotTurnOrdinaryScenesIntoSkipButtons() {
        val file = listOf(MpvChapter("Stop", 1.0), MpvChapter("Introduction to algebra", 40.0),
            MpvChapter("Reopening the shop", 80.0), MpvChapter("The neverending story", 800.0),
            MpvChapter("Scene", 930.0))
        assertTrue(SegmentResolver.resolve(emptyList(), 1400.0, file).isEmpty())
    }

    @Test fun manualActionUsesTheCurrentMarkerAndNeverCrossesFromRecapToIntro() {
        val corrected = SkipSegment(Kind.INTRO, 25.5, 118.3)
        val recap = SkipSegment(Kind.RECAP, 0.0, 25.5)
        val active = listOf(recap, corrected)
        assertEquals(corrected, SkipSegments.manualTarget(active, 25500, Kind.INTRO))
        assertEquals(recap, SkipSegments.manualTarget(active, 25499, Kind.RECAP))
        assertNull(SkipSegments.manualTarget(active, 25500, Kind.RECAP))
        assertNull(SkipSegments.manualTarget(active, 118300, Kind.INTRO))
        assertNull(SkipSegments.manualTarget(emptyList(), 40000, Kind.INTRO))
    }

    @Test fun chainedOverlapsKeepObservedBoundariesInEveryOrder() {
        val chain = listOf(10.0, 18.0, 26.0).map { SegmentCandidate(Kind.INTRO, it, it + 10, Source.CHAPTER, 0.8) }
        for (order in listOf("012", "021", "102", "120", "201", "210")) {
            assertEquals(order, listOf(10.0, 26.0),
                SegmentResolver.resolve(order.map { chain[it.digitToInt()] }, 100.0).map { it.start })
        }
    }

    @Test fun clipsAtStoriesWithoutInventingAnotherSkippableTail() {
        val credits = SegmentCandidate(Kind.CREDITS, 68.0, 100.0, Source.CROWD_API, 0.95)
        val file = listOf(MpvChapter("Post-credits scene", 78.125), MpvChapter("Crédits", 83.0),
            MpvChapter("Mid Credits Scene", 94.0), MpvChapter("Ending a friendship", 96.0))
        val segments = SegmentResolver.resolve(listOf(credits), 100.0, file)
        assertEquals(listOf(SkipSegment(Kind.CREDITS, 68.0, 78.125, manualOnly = true), SkipSegment(Kind.CREDITS, 83.0, 94.0)), segments)
        assertEquals(78.125, SkipSegments.manualTarget(segments, 69000, Kind.CREDITS)!!.end, 0.0)
        assertNull(SkipSegments.manualTarget(segments, 78125, Kind.CREDITS))
    }

    @Test fun aShortSourceInTheNormalEndToleranceCannotCompleteAcrossAStory() {
        for (end in listOf(1498.0, Double.POSITIVE_INFINITY)) {
            val timeline = SegmentResolver.timeline(listOf(SegmentCandidate.story(1480.0, end, Source.CHAPTER)), 1500.0)
            assertTrue(timeline.endsBeforeStory(1_490_000L, 1_500_000L))
            assertTrue(!timeline.endsBeforeStory(1_499_500L, 1_500_000L))
        }
        val after = SegmentResolver.timeline(listOf(SegmentCandidate.story(1480.0, 1490.0, Source.CHAPTER)), 1500.0)
        assertTrue(!after.endsBeforeStory(1_490_000L, 1_500_000L))
        assertTrue(!SegmentResolver.timeline(emptyList(), 1500.0).endsBeforeStory(1_490_000L, 1_500_000L))
    }

    @Test fun aLateDurationRevisionRetiresOldButtonsWithoutCompletingAcrossUnresolvedTiming() {
        val first = SegmentResolver.timeline(listOf(
            SegmentCandidate(Kind.CREDITS, 1300.0, 1500.0, Source.CROWD_API, 0.9, releaseMatched = true),
            SegmentCandidate.story(1480.0, 1498.0, Source.CROWD_API)), 1500.0)
        assertTrue(first.endsBeforeStory(1_490_000L, 1_500_000L))
        val fresh = SegmentResolver.timeline(emptyList(), 1500.001)
        assertTrue(fresh.segments.isEmpty())
        assertTrue(fresh.endsBeforeStory(1_490_000L, 1_500_001L, pending = true))
        assertTrue(!fresh.endsBeforeStory(1_499_500L, 1_500_001L, pending = true))
        assertTrue(!fresh.endsBeforeStory(1_490_000L, 1_500_001L, pending = false))
    }
}
