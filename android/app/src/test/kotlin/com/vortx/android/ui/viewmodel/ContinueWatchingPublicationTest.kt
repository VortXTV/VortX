package com.vortx.android.ui.viewmodel

import com.vortx.android.sources.SourceRequestFence
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class ContinueWatchingPublicationTest {
    @Test fun anApprovedEpisodeMayStartBeforeTheFinalUnrelatedReply() = runTest {
        val fence = SourceRequestFence("owner")
        val token = fence.begin("owner", "show:1:3")
        val active = MutableStateFlow(EpisodeSourceSettlement(token))
        val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
        val rows = MutableStateFlow("other")
        val pending = async {
            awaitRememberedPublication(null, active, complete, { fence.accepts(it, "owner") }, rows,
                { request, row -> request === token && row == "watched" }) { error("Should not wait for all providers") }
        }
        runCurrent()
        assertFalse(pending.isCompleted)
        rows.value = "watched"
        runCurrent()
        assertTrue(pending.isCompleted)
        assertEquals(token to "watched", pending.await())
        assertNull(complete.value)
        assertEquals(0L, testScheduler.currentTime)
    }

    @Test fun replayedRowsCannotWinAfterOwnerOrEligibilityChanges() = runTest {
        for (switch in listOf(true, false)) {
            val fence = SourceRequestFence("owner")
            val token = fence.begin("owner", "show:1:3")
            val active = MutableStateFlow(EpisodeSourceSettlement(token))
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val rows = MutableStateFlow("other")
            var checks = 0
            val pending = async {
                awaitRememberedPublication(token, active, complete, { fence.accepts(it, "owner") }, rows,
                    { _, row -> row == "watched" && ++checks == 1 }) { error("Invalidated click") }
            }
            runCurrent()
            if (switch) fence.invalidate("other")
            rows.value = "watched"
            assertNull(pending.await())
            assertEquals(if (switch) 0 else 2, checks)
            assertEquals(0L, testScheduler.currentTime)
        }
    }

    @Test fun absenceOrInvalidationNeverLetsAnUnverifiedPartialStart() = runTest {
        for (replace in listOf(false, true)) {
            val fence = SourceRequestFence("owner")
            val token = fence.begin("owner", "show:1:3")
            val active = MutableStateFlow(EpisodeSourceSettlement(token))
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val rows = MutableStateFlow("other")
            val pending = async {
                awaitRememberedPublication(token, active, complete, { fence.accepts(it, "owner") }, rows,
                    { _, row -> row == "watched" }) { "settled" }
            }
            runCurrent()
            assertFalse(pending.isCompleted)
            if (replace) {
                active.value = EpisodeSourceSettlement(fence.begin("owner", token.targetId))
                rows.value = "watched"
            } else complete.value = token
            assertEquals(if (replace) null else token to "settled", pending.await())
        }
    }
}
