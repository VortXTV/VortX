package com.vortx.android.skip

import com.vortx.android.skip.SegmentCandidate.Source
import com.vortx.android.skip.SkipSegment.Kind
import org.junit.Assert.*
import org.junit.Test

class IntroPromptTimingTest {
    private val intro = SkipSegment(Kind.INTRO, 20.125, 55.375)
    private val timeline = SkipTimeline(listOf(intro), 0.0)

    @Test fun leadingPromptUsesExactStartAndOriginalTargetWithoutChangingTheAutomaticWindow() {
        val timing = timeline.introPrompts(-4)
        assertNull(timing.at(timeline.segments, 16_124))
        assertSame(intro, timing.at(timeline.segments, 16_125))
        assertNull(SkipSegments.activeAt(timeline.segments, 16_125))
        assertSame(intro, SkipSegments.manualTarget(timeline.segments, 16_125, Kind.INTRO, timing))
        assertNull(SkipSegments.manualTarget(timeline.segments, 16_125, Kind.RECAP, timing))
        assertNull(SkipSegments.manualTarget(emptyList(), 16_125, Kind.INTRO, timing))
        assertSame(intro, timing.at(timeline.segments, 55_374))
        assertNull(timing.at(timeline.segments, 55_375))
        assertNull(timing.at(listOf(intro.copy(end = 45.0)), 16_125))
        assertEquals(55_375L, AutoSkipSegmentKey(intro).endMilliseconds)
    }

    @Test fun limitsFloorAtZeroAndLeaveAnActionableSecondEvenOnAClippedIntro() {
        assertEquals(-10, IntroPromptTiming.clamp(Int.MIN_VALUE))
        assertEquals(10, IntroPromptTiming.clamp(Int.MAX_VALUE))
        for ((start, end) in listOf(3.125 to 8.125, 0.0 to 0.375)) {
            val span = intro.copy(start = start, end = end)
            val markers = SkipTimeline(listOf(span), 0.0)
            val early = markers.introPrompts(-10)
            val late = markers.introPrompts(10)
            assertSame(span, early.at(markers.segments, 0))
            val shown = ((end - 1.0).coerceAtLeast(start) * 1000).toLong()
            if (shown > 0L) assertNull(late.at(markers.segments, shown - 1))
            assertSame(span, late.at(markers.segments, shown))
            assertNull(late.at(markers.segments, (end * 1000).toLong()))
        }
        assertNull(timeline.introPrompts(-10).at(timeline.segments, -1))
        assertNull(timeline.introPrompts(Int.MIN_VALUE).at(timeline.segments, 10_124))
        assertSame(intro, timeline.introPrompts(Int.MAX_VALUE).at(timeline.segments, 30_125))
    }

    @Test fun earlierNeverJumpsAnInterveningCueOrProtectedSceneAndWaitsForMarkers() {
        val markers = SegmentResolver.timeline(listOf(
            SegmentCandidate(Kind.RECAP, 11.5, 16.5, Source.CHAPTER, 1.0),
            SegmentCandidate.story(17.0, 19.25, Source.CHAPTER),
            SegmentCandidate(Kind.INTRO, intro.start, intro.end, Source.SERVER, 1.0),
            SegmentCandidate.story(93.0, 95.5, Source.CHAPTER),
        ), 100.0)
        val timing = markers.introPrompts(-10)
        val segments = markers.segments
        assertNull(timing.at(segments, 10_125))
        assertEquals(Kind.RECAP, timing.at(segments, 11_500)?.kind)
        for (p in listOf(16_500L, 17_500L, 19_249L)) assertNull(timing.at(segments, p))
        assertEquals(intro.copy(serverPrompt = true), timing.at(segments, 19_250))
        assertEquals(95.5, markers.protectedUntil, 0.0)
        assertNull(markers.introPrompts(-10, waitingForMarkers = true).at(segments, 19_250))
        val incomplete = SegmentResolver.timeline(listOf(SegmentCandidate.incompleteCache,
            SegmentCandidate(Kind.INTRO, 20.125, 55.375, Source.CHAPTER, 1.0)), 100.0)
        assertNull(incomplete.introPrompts(-10).at(incomplete.segments, 19_250))
        val pair = SkipTimeline(listOf(segments.first(), intro), 0.0)
        val lead = pair.introPrompts(-10)
        assertNull(lead.at(pair.segments, 10_125))
        assertSame(intro, lead.at(pair.segments, 16_500))
    }

    @Test fun automaticCancelIsAlwaysVisibleAndManualDelayCannotRescheduleAutomaticSeeks() {
        val manual = timeline.introPrompts(8)
        assertNull(manual.at(timeline.segments, 28_124))
        assertSame(intro, manual.at(timeline.segments, 28_125))
        assertNull(SkipSegments.manualTarget(timeline.segments, 28_124, Kind.INTRO, manual))
        for (offset in listOf(-10, 0, 10)) {
            val timing = timeline.introPrompts(offset)
            val state = AutoSkipCountdownState()
            for (p in 10_125L..24_125L step 1_000L) {
                val decision = AutoSkipCountdownPolicy.advance(state, "episode", SkipSegments.activeAt(timeline.segments, p),
                    p, 100_000L, playbackActive = true, delaySeconds = 5.0)
                when {
                    p < 20_125 -> assertEquals(AutoSkipCountdownDecision.Idle, decision)
                    p < 24_125 -> {
                        assertTrue(decision is AutoSkipCountdownDecision.Prompt)
                        val action = timing.presentedAt(timeline.segments, p, decision)!!
                        assertEquals(offset > 0, action.selectsCancel(false))
                        assertTrue(action.selectsCancel(true))
                        if (offset > 0) assertNull(timing.at(timeline.segments, p))
                        else assertSame(intro, timing.at(timeline.segments, p))
                    }
                    else -> assertEquals(55_375L, (decision as AutoSkipCountdownDecision.Skip).targetPositionMs)
                }
            }
        }
        for (span in listOf(intro.copy(serverPrompt = true), intro.copy(manualOnly = true))) {
            val markers = SkipTimeline(listOf(span), 0.0)
            assertNull(markers.introPrompts(8).at(markers.segments, 21_000))
        }
    }

    @Test fun earlyActionsRequireTheExactFreshButtonAndCannotCrossAnUnrelatedIntro() {
        val timing = timeline.introPrompts(-5)
        val unrelated = intro.copy(start = 0.0, end = 10.0)
        assertFalse(timing.acceptsCorrection(unrelated, intro, 16_000))
        assertTrue(timing.acceptsCorrection(intro, intro, 16_000))
        assertTrue(timing.acceptsCorrection(intro.copy(end = 70.0), intro, 21_000))
        assertFalse(timing.acceptsCorrection(unrelated, intro, 21_000))
        assertEquals(10, IntroPromptTiming.previewSecond(-10))
        assertEquals(30, IntroPromptTiming.previewSecond(10))
        assertEquals(20, IntroPromptTiming.previewSecond(0))
    }

    @Test fun resetRestoresExactBoundariesAndNonIntroCuesNeverShift() {
        for (kind in Kind.entries) {
            val span = intro.copy(kind = kind)
            val markers = SkipTimeline(listOf(span), 0.0)
            for (offset in if (kind == Kind.INTRO) listOf(0) else listOf(-10, 0, 10)) {
                val timing = markers.introPrompts(offset)
                for (p in listOf(0L, 10_125L, 20_124L, 20_125L, 55_374L, 55_375L)) {
                    assertEquals(SkipSegments.activeAt(markers.segments, p), timing.at(markers.segments, p))
                }
            }
        }
    }
}
