package com.vortx.android.party

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.withContext
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class WatchPartySearchTest {
    private val match = "A".repeat(43)
    private fun presence(id: String, hint: String? = null) = PartyPresence(
        if (hint == null) PartyStage.SELECTING else PartyStage.WATCHING,
        checkNotNull(WatchPartyWire.titleToken(id)),
        WatchPartyWire.Selection("movie", id, "Title", "", "", 0, 0, hint))

    @Test fun searchOnSelectIsReadOnlyAndReusesOnlyOneCompleteLocalMatch() = runTest {
        var calls = 0
        val responses = CompletableDeferred<Map<String, Int>>()
        val search = WatchPartySearch(backgroundScope) { _, live -> check(live()); calls++; responses.await() }
        fun show(state: PartyPresence) {
            search.observe(state, { testScheduler.currentTime }) { true }
            runCurrent()
        }
        show(presence("tt1234567"))
        assertTrue(search.choice.value!!.searching)
        show(presence("tt1234567", match))
        val second = "B".repeat(42) + "A"
        responses.complete(mapOf(match to 1, second to 2)); runCurrent()
        val choice = checkNotNull(search.choice.value)
        assertEquals(match, choice.match)
        show(presence("tt1234567", second))
        assertNull(search.choice.value?.match)
        assertTrue(search.manual(choice.visit))
        search.pause()
        search.observe(presence("tt1234567", match), { testScheduler.currentTime }) { false }
        show(presence("tt1234567", match))
        assertTrue(search.choice.value!!.manual)
        assertNull(search.choice.value?.match)
        assertEquals(1, calls)
        show(PartyPresence())
        assertNull(search.choice.value)
        assertFalse(search.manual(choice.visit))
    }

    @Test fun openBeforeHostChoosesArmsFirstMatchOnlyAndCannotFollowAReplacementBackToTheSameHint() = runTest {
        val alternate = "B".repeat(42) + "A"
        val replies = CompletableDeferred<Map<String, Int>>()
        val search = WatchPartySearch(backgroundScope) { _, _ -> replies.await() }
        fun observe(hint: String?): PartyRecommendation {
            search.observe(presence("tt1234567", hint), { testScheduler.currentTime }) { true }
            runCurrent()
            return checkNotNull(search.choice.value)
        }
        val opened = observe(null)
        assertTrue(opened.searching)
        assertFalse(opened.autoEligible(opened.autoScope, null))
        observe(match)
        replies.complete(mapOf(match to 1, alternate to 1))
        runCurrent()
        val first = observe(match)
        assertSame(opened.visit, first.visit)
        assertTrue(first.autoEligible(opened.autoScope, null))
        assertFalse(first.autoEligible(opened.autoScope, opened.visit))
        val changed = observe(alternate)
        assertSame(opened.visit, changed.visit)
        assertFalse(changed.autoEligible(opened.autoScope, null))
        val returned = observe(match)
        assertFalse(returned.autoEligible(opened.autoScope, null))
        assertTrue(search.manual(returned.visit))
        assertFalse(observe(match).autoEligible(returned.autoScope, null))
    }

    @Test fun ordinaryPickCancelsPendingAndFailedResolutionsStayManualAfterReturning() = runTest {
        val delayed = CompletableDeferred<Map<String, Int>>()
        val search = WatchPartySearch(backgroundScope) { _, _ -> withContext(NonCancellable) { delayed.await() } }
        fun observe(id: String) {
            search.observe(presence(id, match), { testScheduler.currentTime }) { true }
            runCurrent()
        }
        observe("tt1234567")
        val original = requireNotNull(search.choice.value)
        assertFalse(search.manualFor("tt1234568"))
        assertTrue(search.manualFor("tt1234567"))
        delayed.complete(mapOf(match to 1))
        runCurrent()
        search.pause()
        observe("tt1234567")
        val kept = requireNotNull(search.choice.value)
        assertSame(original.visit, kept.visit)
        assertTrue(kept.manual)
        assertNull(kept.match)
        observe("tt1234568")
        assertFalse(search.manualFor("tt1234567"))
        assertFalse(search.choice.value!!.manual)
        advanceTimeBy(1501); runCurrent()
        assertEquals(match, search.choice.value?.match)
    }

    @Test fun staleCompletionAndRepeatedSameTitleCannotReclaimGuestOrCrossProfile() = runTest {
        var allowed = true
        val replies = mutableListOf<CompletableDeferred<Map<String, Int>>>()
        val search = WatchPartySearch(backgroundScope) { _, _ ->
            val wait = CompletableDeferred<Map<String, Int>>()
            replies += wait
            withContext(NonCancellable) { wait.await() }
        }
        fun show(id: String) {
            search.observe(presence(id, match), { testScheduler.currentTime }) { allowed }
            runCurrent()
        }
        show("tt1234567")
        val first = search.choice.value!!.visit
        show("tt1234568")
        show("tt1234567")
        assertEquals(1, replies.size)
        assertNotSame(first, search.choice.value!!.visit)
        replies.first().complete(mapOf(match to 1)); runCurrent()
        assertNull(search.choice.value?.match)
        advanceTimeBy(1501); runCurrent()
        assertEquals(2, replies.size)
        allowed = false
        replies.last().complete(mapOf(match to 1)); runCurrent()
        assertNull(search.choice.value?.match)
        search.clear()
        show("tt1234567")
        assertNull(search.choice.value)
    }
}
