package com.vortx.android.skip

import com.vortx.android.skip.SegmentCandidate.Source
import com.vortx.android.skip.SkipSegment.Kind
import org.junit.Assert.*
import org.junit.Test

class ServerSkipPolicyTest {
    private val server = SegmentCandidate(Kind.INTRO, 20.0, 70.0, Source.SERVER, 0.95)
    private val estimate = SegmentCandidate(Kind.INTRO, 5.0, 60.0, Source.CROWD_API, 1.0)

    @Test fun explicitBoundariesWinEvenOverHigherConfidenceAndDifferentLabels() {
        val manual = SegmentCandidate(Kind.RECAP, 25.0, 55.0, Source.MANUAL, 0.25)
        val tail = SegmentCandidate(Kind.CREDITS, 820.0, 900.0, Source.CHAPTER, 0.8)
        val all = listOf(estimate, server, manual, server, tail)
        for (candidates in listOf(all, all.reversed())) {
            assertEquals(listOf(SkipSegment(Kind.RECAP, 25.0, 55.0), SkipSegment(Kind.CREDITS, 820.0, 900.0)),
                SegmentResolver.resolve(candidates, 900.0))
        }
    }

    @Test fun noAutomaticSeekForServerEvidenceAndNoDuplicatePillAcrossOverlaps() {
        val secondEstimate = estimate.copy(start = 61.0, end = 90.0)
        val span = SegmentResolver.resolve(listOf(estimate, server, secondEstimate), 900.0).single()
        assertEquals(SkipSegment(Kind.INTRO, 20.0, 70.0, serverPrompt = true), span)
        val state = AutoSkipCountdownState()
        for (position in 20_000L..32_000L step 1_000L) {
            assertEquals(AutoSkipCountdownDecision.Idle, AutoSkipCountdownPolicy.advance(state, "same",
                span, position, 900_000L, playbackActive = true, delaySeconds = span.automaticDelaySeconds(5)))
        }
        assertEquals(AutoSkipSegmentKey(span), state.activeSegment)
        assertFalse(state.isSuppressed(span))
        assertEquals(0.0, SegmentResolver.resolve(listOf(estimate), 900.0).single().automaticDelaySeconds(5), 0.0)
        val matched = estimate.copy(releaseMatched = true)
        assertEquals(5.0, SegmentResolver.resolve(listOf(matched), 900.0).single().automaticDelaySeconds(5), 0.0)
    }

    @Test fun invalidServerIntervalsCannotDisplaceAnExistingEstimate() {
        for (bad in listOf(server.copy(start = -1.0), server.copy(start = Double.NaN),
            server.copy(end = Double.POSITIVE_INFINITY), server.copy(end = 24.0),
            server.copy(end = 700.0), server.copy(kind = Kind.CREDITS, start = 500.0, end = 901.0))) {
            assertEquals(listOf(SkipSegment(Kind.INTRO, 5.0, 60.0, manualOnly = true)),
                SegmentResolver.resolve(listOf(bad, estimate), 900.0))
        }
    }
}
