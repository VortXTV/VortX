package com.vortx.android.player.queue

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.io.File
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PlaybackQueueOrderTest {
    private val owner = ContinueWatchingOwner("p", "a", "principal", true, 7)
    private fun movie(i: Int) = MetaItem("tt100000$i", MediaType.MOVIE, "Title $i")

    private class Disk : PlaybackQueuePersistence {
        val writes = mutableListOf<List<PlaybackQueueEntry>>()
        override fun read(key: String): String? = null
        override fun write(key: String, value: String): Boolean {
            writes += PlaybackQueueCodec.decode(value)
            return true
        }
    }

    private fun PlaybackQueueStore.visible(hidden: String? = null) =
        PlaybackQueuePresentation.project(state.value, owner, { owner }) { items, _ ->
            Result.success(items.filterNot { it.id == hidden })
        }

    @Test fun stableShuffleLeavesCatalogOrderOnDiskAndTurningItOffRestoresOnlyUpcomingRows() = runTest {
        val disk = Disk()
        val queue = PlaybackQueueStore(disk, this, { owner }, StandardTestDispatcher(testScheduler))
        queue.bindOwner(owner)
        runCurrent()
        assertTrue(queue.appendCandidates(owner, listOf(movie(1), movie(2), movie(1), movie(3))))
        runCurrent()
        val initial = queue.visible()
        val original = initial.entries
        val old = requireNotNull(queue.captureVisible(initial, original.first()))
        assertTrue(queue.toggleOrder(initial, QueueOrderAction.SHUFFLE, 77))
        val shuffled = queue.visible()
        assertEquals(shuffled, queue.visible())
        assertNotEquals(original, shuffled.entries)
        assertEquals(original.toSet(), shuffled.entries.toSet())
        assertEquals(original.map { it.item }, queue.playlistSnapshot(owner)?.items)
        assertFalse(queue.toggleOrder(initial, QueueOrderAction.REPEAT_ALL))
        assertFalse(queue.accepts(old))
        assertNull(queue.captureVisible(initial, original.first()))
        assertTrue(queue.toggleOrder(shuffled, QueueOrderAction.SHUFFLE))
        assertEquals(original, queue.visible().entries)
        assertTrue(queue.toggleOrder(queue.visible(), QueueOrderAction.SHUFFLE, 77))
        assertEquals(shuffled.entries, queue.visible().entries)
        runCurrent()
        assertEquals(listOf(original), disk.writes)
        val first = requireNotNull(queue.captureVisible(queue.visible(), shuffled.entries.first()))
        assertTrue(queue.consumeAfterAccepted(first))
        assertEquals(shuffled.entries.drop(1), queue.visible().entries)
        assertTrue(queue.toggleOrder(queue.visible(), QueueOrderAction.SHUFFLE))
        runCurrent()
        assertEquals(original - first.entry, queue.visible().entries)
        assertEquals(original - first.entry, disk.writes.last())
    }

    @Test fun repeatRequiresExplicitPlayAndExactMountedCompletionFiltersIneligibleRowsAndNeverPersistsReplays() = runTest {
        val disk = Disk()
        var account = owner
        val queue = PlaybackQueueStore(disk, this, { account }, StandardTestDispatcher(testScheduler))
        queue.bindOwner(owner)
        runCurrent()
        assertTrue(queue.appendCandidates(owner, (1..3).map(::movie)))
        val original = queue.visible().entries
        val hidden = movie(2).id
        assertTrue(queue.toggleOrder(queue.visible(hidden), QueueOrderAction.REPEAT_ALL))
        val first = requireNotNull(queue.captureVisible(queue.visible(hidden), original.first()))
        val mount = Any()
        assertNull(queue.captureNext(queue.visible(hidden), owner, null, mount))
        assertTrue(queue.consumeAfterAccepted(first))
        assertFalse(queue.consumeAfterAccepted(first))
        assertNull(queue.captureNext(queue.visible(hidden), owner, first, mount))
        first.bindMount(mount)
        assertNull(queue.captureNext(queue.visible(movie(1).id), owner, first, mount))
        assertNull(queue.captureNext(queue.visible(hidden), owner, first, Any()))
        assertNull(queue.captureVisible(queue.visible(hidden), original[1]))
        val second = requireNotNull(queue.captureNext(queue.visible(hidden), owner, first, mount))
        assertEquals(original.last(), second.entry)
        assertTrue(queue.consumeAfterAccepted(second))
        second.bindMount(mount)
        assertNull(queue.captureNext(queue.visible(hidden), owner, first, mount))
        assertEquals(original.first(), queue.captureNext(queue.visible(hidden), owner, second, mount)?.entry)
        runCurrent()
        assertEquals(listOf(original[1]), disk.writes.last())
        assertEquals(listOf(movie(2)), queue.playlistSnapshot(owner)?.items)
        val shown = queue.visible(hidden)
        assertTrue(queue.toggleOrder(shown, QueueOrderAction.SHUFFLE, 42))
        assertEquals(second.entry, queue.visible(hidden).entries.last())
        assertNull(queue.captureNext(shown, owner, second, mount))
        assertTrue(queue.toggleOrder(queue.visible(hidden), QueueOrderAction.SHUFFLE))
        second.retireMount()
        assertNull(queue.captureNext(queue.visible(hidden), owner, second, mount))
        assertTrue(queue.toggleOrder(queue.visible(hidden), QueueOrderAction.REPEAT_ALL))
        assertEquals(listOf(original[1]), queue.visible().entries)
        account = owner.copy(revision = owner.revision + 1)
        assertFalse(queue.toggleOrder(queue.visible(), QueueOrderAction.REPEAT_ALL))
        queue.bindOwner(account)
        runCurrent()
        assertFalse(queue.state.value.order.repeatAll)
        assertNull(queue.state.value.order.shuffle)
    }

    @Test fun profileChangeRetiresActiveRepeatBeforeAndAfterBindingTheNewQueue() = runTest {
        var account = owner
        val queue = PlaybackQueueStore(Disk(), this, { account }, StandardTestDispatcher(testScheduler))
        queue.bindOwner(owner)
        runCurrent()
        assertTrue(queue.appendCandidates(owner, (1..3).map(::movie)))
        assertTrue(queue.toggleOrder(queue.visible(), QueueOrderAction.REPEAT_ALL))
        assertTrue(queue.toggleOrder(queue.visible(), QueueOrderAction.SHUFFLE, 77))
        val first = requireNotNull(queue.captureVisible(queue.visible(), queue.visible().entries.first()))
        assertTrue(queue.consumeAfterAccepted(first))
        val mount = Any()
        first.bindMount(mount)
        val shown = queue.visible()
        val next = requireNotNull(queue.captureNext(shown, owner, first, mount))
        assertTrue(queue.accepts(next))

        account = ContinueWatchingOwner("other", "a", "principal", true, 8)
        assertNull(queue.captureNext(shown, owner, first, mount))
        assertFalse(queue.consumeAfterAccepted(next))
        queue.bindOwner(account)
        runCurrent()
        assertFalse(queue.state.value.order.repeatAll)
        assertNull(queue.state.value.order.shuffle)
        assertNull(queue.captureNext(shown, owner, first, mount))

        account = owner.copy(revision = 9)
        queue.bindOwner(account)
        runCurrent()
        assertFalse(queue.accepts(next))
        assertNull(queue.captureNext(shown, owner, first, mount))
    }

    @Test fun priorityAndRemovalPreserveTheRemainingCycleAndRemovingTheMountRevokesRepeat() = runTest {
        for (shuffle in listOf(false, true)) {
            val queue = PlaybackQueueStore(Disk(), this, { owner }, StandardTestDispatcher(testScheduler))
            queue.bindOwner(owner)
            runCurrent()
            assertTrue(queue.appendCandidates(owner, (1..3).map(::movie)))
            assertTrue(queue.toggleOrder(queue.visible(), QueueOrderAction.REPEAT_ALL))
            if (shuffle) assertTrue(queue.toggleOrder(queue.visible(), QueueOrderAction.SHUFFLE, 75))
            val order = queue.visible().entries
            val first = requireNotNull(queue.captureVisible(queue.visible(), order[1]))
            assertTrue(queue.consumeAfterAccepted(first))
            val remaining = listOf(order[2], order[0], order[1])
            assertEquals(remaining, queue.visible().entries)
            assertTrue(queue.add(owner, movie(4), playNext = true))
            val priority = queue.visible().entries.first()
            assertEquals(movie(4), priority.item)
            val played = requireNotNull(queue.captureVisible(queue.visible(), priority))
            val mount = Any()
            assertTrue(queue.consumeAfterAccepted(played))
            played.bindMount(mount)
            assertEquals(remaining + priority, queue.visible().entries)
            assertTrue(queue.remove(owner, priority.id))
            assertEquals(remaining, queue.visible().entries)
            assertNull(queue.captureNext(queue.visible(), owner, played, mount))
        }
    }

    @Test fun modeChangeReusesOnlyAnUnchangedAdmissionAndNeverRestoresHiddenItems() = runTest {
        val queue = PlaybackQueueStore(Disk(), this, { owner }, StandardTestDispatcher(testScheduler))
        queue.bindOwner(owner)
        runCurrent()
        assertTrue(queue.appendCandidates(owner, (1..4).map(::movie)))
        val before = queue.state.value
        val admitted = queue.visible(movie(2).id)
        assertTrue(queue.toggleOrder(admitted, QueueOrderAction.SHUFFLE, 33))
        val now = queue.state.value
        fun reorder(source: PlaybackQueueState) = PlaybackQueuePresentation.modeChange(before, admitted, source)
        assertEquals(queue.visible(movie(2).id), reorder(now))
        assertNull(reorder(now.copy(owner = owner.copy(revision = 9))))
        assertNull(reorder(now.copy(ready = false)))
        assertNull(reorder(now.copy(revision = now.revision + 1)))
        assertNull(reorder(now.copy(entries = listOf(now.entries.first().copy(item = movie(6))))))
        assertNull(PlaybackQueuePresentation.modeChange(before, admitted.copy(ready = false), now))
    }

    @Test fun bothHostsUseTheVisibleQueueAndOnlyNaturalEndAdvancesRepeat() {
        val root = File("src/main/kotlin/com/vortx/android/ui")
        val sheet = File(root, "components/PlaybackQueueSheet.kt").readText()
        assertTrue("Shuffle" in sheet && "Repeat all" in sheet)
        assertTrue("PlaybackQueuePresentation.modeChange(" in sheet)
        assertTrue("it.profile == profile && it.policyEpoch == policyEpoch" in sheet)
        assertTrue("onOpenQueue" in File(root, "screens/SavedPlaylistScreen.kt").readText())
        for (host in listOf("VortXApp.kt", "tv/TvApp.kt")) {
            val body = File(root, host).readText()
            assertTrue("onOpenQueue =" in body && "onOrder =" in body)
            assertTrue("captureVisible(" in body)
            assertTrue("captureNext(" in body.substringAfter("onQueueNaturalEnd = {").take(1550))
            assertTrue("!ownsReplacement()" in body.substringAfter("onQueueNaturalEnd = {").take(1550))
            assertTrue("consumeAfterAccepted(" in body)
            assertTrue("if (automatic) null else captureProviderGesture()" in body)
        }
    }
}
