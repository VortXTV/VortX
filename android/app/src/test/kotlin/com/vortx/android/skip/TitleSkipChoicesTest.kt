package com.vortx.android.skip

import com.vortx.android.player.replayAutomaticTails
import com.vortx.android.skip.SegmentCandidate.Source
import com.vortx.android.skip.SkipSegment.Kind
import org.junit.Assert.*
import org.junit.Test

class TitleSkipChoicesTest {
    private val file = listOf(
        SegmentCandidate(Kind.RECAP, 0.0, 19.0, Source.CHAPTER, .8),
        SegmentCandidate(Kind.INTRO, 21.0, 65.0, Source.CHAPTER, .8),
        SegmentCandidate(Kind.CREDITS, 850.0, 900.0, Source.CHAPTER, .8),
        SegmentCandidate(Kind.PREVIEW, 810.0, 840.0, Source.CHAPTER, .8),
    )

    @Test fun profileOptOutAndOffApplyOnlyToInheritedTypesAndThePreviewIsUnchanged() {
        val defaults = TitleSkipChoices()
        assertEquals(SegmentResolver.timeline(file, 900.0), defaults.plan(file, 900.0).timeline)
        val allOff = AutoSkipKinds(false, false)
        for (kind in listOf(Kind.INTRO, Kind.RECAP, Kind.CREDITS)) {
            val choices = defaults.with(kind, SegmentChoice(SkipMode.AUTO))
            val plan = choices.plan(file, 900.0)
            for (span in plan.timeline.segments) {
                val chosen = span.kind == kind
                assertEquals(if (chosen) 5.0 else 0.0, span.automaticDelaySeconds(0, allOff), 0.0)
                assertEquals(if (chosen || span.kind in setOf(Kind.CREDITS, Kind.PREVIEW)) 17.0 else 0.0,
                    span.automaticDelaySeconds(17, allOff), 0.0)
            }
            assertEquals(if (kind == Kind.CREDITS) listOf(850_000L until 900_000L) else emptyList<LongRange>(),
                replayAutomaticTails(plan.timeline.segments, false, 0, allOff, AutoSkipCountdownState()))
            assertEquals(defaults, choices.with(kind, SegmentChoice()))
        }
    }

    @Test fun askNeverAndVisibilityDoNotEraseAnExplicitActionOrCreateAnInvisibleCountdown() {
        for (mode in SkipMode.entries) for (visible in listOf(false, true)) {
            val choices = TitleSkipChoices(intro = SegmentChoice(mode, visible))
            val plan = choices.plan(file, 900.0)
            val list = plan.timeline.segments
            val span = list.single { it.kind == Kind.INTRO }
            val prompts = plan.timeline.introPrompts(-5)
            val manual = visible && mode != SkipMode.NEVER
            assertEquals(span, SkipSegments.manualTarget(list, 21_000, Kind.INTRO, prompts))
            assertEquals(manual, prompts.presentedAt(list, 20_000, AutoSkipCountdownDecision.Idle) != null)
            assertEquals(manual, prompts.presentedAt(list, 21_000, AutoSkipCountdownDecision.Idle) != null)
            val auto = mode == SkipMode.AUTO || mode == SkipMode.INHERIT
            assertEquals(if (auto) 5.0 else 0.0, span.automaticDelaySeconds(5), 0.0)
            val pending = AutoSkipCountdownDecision.Prompt(AutoSkipSegmentKey(span), 3.0)
            val shown = prompts.presentedAt(list, 23_000, pending)
            if (auto) {
                assertEquals(3, shown!!.remainingSeconds)
                assertEquals(manual, shown.manual)
                assertEquals(!manual, shown.selectsCancel(false))
            } else assertNull(shown?.remainingSeconds)
            assertTrue(list.single { it.kind == Kind.RECAP }.promptVisible)
        }
    }

    @Test fun scenesAndIncompleteTailsAlwaysOverrideAChoice() {
        val auto = TitleSkipChoices(credits = SegmentChoice(SkipMode.AUTO))
        val raw = file + SegmentCandidate.story(871.25, 895.0, Source.CHAPTER)
        val timeline = auto.plan(raw, 900.0).timeline
        assertTrue(timeline.holdsAdvance(880_000))
        assertNull(SkipSegments.activeAt(timeline.segments, 874_000))
        assertEquals(871.25, timeline.segments.last().end, 0.0)
        val pending = auto.plan(raw + SegmentCandidate.incompleteCache, 900.0).timeline
        assertTrue(pending.holdsAdvance(899_999))
        assertEquals(0.0, pending.segments.last().automaticDelaySeconds(5), 0.0)
        assertEquals(0.0, auto.plan(raw, 900.0, waiting = true).timeline.segments.last().automaticDelaySeconds(5), 0.0)
    }
}
