package com.vortx.android.skip

import org.junit.Assert.*
import org.junit.Test

class TitleCountdownTest {
    @Test fun changingEligibilityDoesNotSpendAnOldCountdownOrForgetCancellation() {
        val state = AutoSkipCountdownState()
        val span = SkipSegment(SkipSegment.Kind.INTRO, 5.0, 80.0)
        fun advance(second: Long, delay: Double) = AutoSkipCountdownPolicy.advance(
            state, "episode", span, second * 1000, 100_000, playbackActive = true, delaySeconds = delay,
        )
        for (second in 5L..9L) advance(second, 5.0)
        val epoch = state.epoch
        assertEquals(AutoSkipCountdownDecision.Idle, advance(10, 0.0))
        assertFalse(AutoSkipCountdownPolicy.isCurrent(state, "episode", span, epoch))
        val resumed = advance(11, 5.0)
        assertEquals(AutoSkipCountdownDecision.Prompt(AutoSkipSegmentKey(span), 5.0), resumed)
        AutoSkipCountdownPolicy.cancel(state, span)
        assertEquals(AutoSkipCountdownDecision.Idle, advance(12, 0.0))
        for (second in 13L..19L) assertEquals(AutoSkipCountdownDecision.Idle, advance(second, 3.0))
    }

    @Test fun aDeliberateMenuActionCanStillSkipAfterCancelButNeverDoubleCommits() {
        val state = AutoSkipCountdownState()
        val marker = SkipSegment(SkipSegment.Kind.RECAP, 0.0, 55.0)
        AutoSkipCountdownPolicy.bindMedia(state, "episode")
        AutoSkipCountdownPolicy.cancel(state, marker)
        assertTrue(state.isSuppressed(marker))
        assertTrue(state.canSkipFromMenu(marker))
        AutoSkipCountdownPolicy.complete(state, marker)
        assertFalse(state.canSkipFromMenu(marker))
        AutoSkipCountdownPolicy.bindMedia(state, "next")
        assertTrue(state.canSkipFromMenu(marker))
    }

    @Test fun equivalentCorrectionsRetainCancellationAndCompletionButNotPendingAuthority() {
        val original = SkipSegment(SkipSegment.Kind.INTRO, 30.0, 90.0)
        val replacement = original.copy(start = 31.0, end = 92.0)
        for (dismissed in listOf(true, false)) {
            val state = AutoSkipCountdownState()
            fun sample(episode: String, span: SkipSegment, second: Long) = AutoSkipCountdownPolicy.advance(
                state, episode, span, second * 1000, 300_000, playbackActive = true, delaySeconds = 2.0,
            )
            sample("first", original, 30)
            val before = state.epoch
            if (dismissed) AutoSkipCountdownPolicy.cancel(state, original) else AutoSkipCountdownPolicy.complete(state, original)
            for (second in 31L..36L) {
                assertEquals(AutoSkipCountdownDecision.Idle, sample("first", replacement, second))
            }
            assertFalse(AutoSkipCountdownPolicy.isCurrent(state, "first", original, before))
            assertFalse(AutoSkipCountdownPolicy.isCurrent(state, "first", original, state.epoch))
            assertTrue(state.isSuppressed(replacement))
            assertEquals(dismissed, state.canSkipFromMenu(replacement))
            for (distinct in listOf(original.copy(start = 32.001), original.copy(end = 87.999),
                replacement.copy(kind = SkipSegment.Kind.RECAP), original.copy(start = 120.0, end = 175.0))) {
                assertFalse(state.isSuppressed(distinct))
            }
            assertTrue(sample("first", original.copy(start = 32.001), 37) is AutoSkipCountdownDecision.Prompt)
            assertTrue(sample("next", replacement, 31) is AutoSkipCountdownDecision.Prompt)
        }
    }
}
