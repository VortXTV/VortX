package com.vortx.android.skip

import org.junit.Assert.*
import org.junit.Test

class SkipPromptTest {
    private val span = SkipSegment(SkipSegment.Kind.INTRO, 20.125, 55.375)
    private val timeline = SkipTimeline(listOf(span), 0.0)
    private val delayed = timeline.introPrompts(10)
    private val countdown = AutoSkipCountdownDecision.Prompt(AutoSkipSegmentKey(span), 12.1)

    @Test fun onlyCancelIsOfferedDuringTheDelayAndTheManualActionAppearsAtExactlyTenSeconds() {
        val early = delayed.presentedAt(timeline.segments, 20_125, countdown)!!
        assertSame(span, early.segment)
        assertEquals(13, early.remainingSeconds)
        assertFalse(early.manual)
        assertTrue(early.selectsCancel(false))
        assertTrue(early.selectsCancel(true))
        assertNull(SkipSegments.manualTarget(timeline.segments, 30_124, span.kind, delayed))
        val later = delayed.presentedAt(timeline.segments, 30_125, countdown)!!
        assertTrue(later.manual)
        assertFalse(later.selectsCancel(false))
        assertTrue(later.selectsCancel(true))
        assertSame(span, SkipSegments.manualTarget(timeline.segments, 30_125, span.kind, delayed))
        assertNull(delayed.presentedAt(timeline.segments, 55_375, countdown))
    }

    @Test fun staleOrInapplicableCountdownCannotExposeAnyActionDuringTheDelay() {
        assertNull(delayed.presentedAt(timeline.segments, 20_125, AutoSkipCountdownDecision.Idle))
        assertNull(delayed.presentedAt(timeline.segments, 19_125, countdown))
        assertNull(delayed.presentedAt(timeline.segments, 20_125, countdown.copy(segment =
            AutoSkipSegmentKey(span.copy(end = 56.0)))))
        for (marker in listOf(span.copy(serverPrompt = true), span.copy(manualOnly = true))) {
            val markers = listOf(marker)
            val timing = SkipTimeline(markers, 0.0).introPrompts(10)
            assertNull(timing.presentedAt(markers, 20_125, countdown))
            assertNull(timing.presentedAt(markers, 30_125, countdown)!!.remainingSeconds)
        }
        val lead = timeline.introPrompts(-5).presentedAt(timeline.segments, 16_000, countdown)!!
        assertTrue(lead.manual)
        assertNull(lead.remainingSeconds)
        assertFalse(lead.selectsCancel(true))
    }
}
