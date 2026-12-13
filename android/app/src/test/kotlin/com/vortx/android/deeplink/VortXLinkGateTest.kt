package com.vortx.android.deeplink

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.ContinueWatchingSnapshot
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * The Android shells ask [VortXLinkGate] whether a delivered link may open its title page once the picker and any
 * PIN are done. These are the Kids rule and its wait, the same as Apple TV, iPhone, iPad and Mac.
 */
class VortXLinkGateTest {
    private val link = VortXDeepLink(MediaType.SERIES, "tt1", season = 2, episode = 3, startSeconds = 90)
    private val event = VortXDeepLinkEvent(link, sequence = 7)

    private class Clock {
        var now = 0L
        val pauses = mutableListOf<Long>()
        suspend fun pause(ms: Long) {
            pauses += ms
            now += ms
        }
    }

    private fun gate(clock: Clock, logs: MutableList<String> = mutableListOf()) =
        VortXLinkGate(now = { clock.now }, pause = clock::pause, log = { logs += it })

    @Test fun `a profile that is not Kids opens at once without reading Continue Watching`() = runBlocking {
        val clock = Clock()
        var reads = 0
        val result = gate(clock).admit(event, isKids = { false }) { reads++; KidsContinueWatching(true, false) }
        assertEquals(VortXDeepLinks.Admission.OPEN, result)
        assertEquals(0, reads)
        assertTrue(clock.pauses.isEmpty())
    }

    @Test fun `a Kids profile opens a title in its own Continue Watching`() = runBlocking {
        val result = gate(Clock()).admit(event, isKids = { true }) { KidsContinueWatching(loaded = true, contains = true) }
        assertEquals(VortXDeepLinks.Admission.OPEN, result)
    }

    @Test fun `a Kids profile forgets a link to a title outside its Continue Watching, and the log names no title`() = runBlocking {
        val logs = mutableListOf<String>()
        val result = gate(Clock(), logs).admit(event, isKids = { true }) { KidsContinueWatching(loaded = true, contains = false) }
        assertEquals(VortXDeepLinks.Admission.DROP, result)
        assertEquals(1, logs.size)
        assertTrue(logs.none { it.contains("tt1") })
    }

    @Test fun `a Kids list that never loads is looked at every second and the link is dropped after ten seconds`() = runBlocking {
        val clock = Clock()
        var reads = 0
        val result = gate(clock).admit(event, isKids = { true }) { reads++; KidsContinueWatching.NOT_LOADED }
        assertEquals(VortXDeepLinks.Admission.DROP, result)
        assertEquals(List(10) { VortXLinkGate.HOLD_POLL_MS }, clock.pauses)
        assertEquals(VortXLinkGate.HOLD_LIMIT_MS, clock.now)
        assertEquals(11, reads)
    }

    @Test fun `a Kids list that loads during the wait opens the page`() = runBlocking {
        val clock = Clock()
        var reads = 0
        val result = gate(clock).admit(event, isKids = { true }) {
            reads++
            if (reads < 4) KidsContinueWatching.NOT_LOADED else KidsContinueWatching(loaded = true, contains = true)
        }
        assertEquals(VortXDeepLinks.Admission.OPEN, result)
        assertEquals(3, clock.pauses.size)
    }

    @Test fun `switching to a profile that is not Kids during the wait opens the page`() = runBlocking {
        val clock = Clock()
        var kids = true
        val result = gate(clock).admit(event, isKids = { kids }) {
            kids = false
            KidsContinueWatching.NOT_LOADED
        }
        assertEquals(VortXDeepLinks.Admission.OPEN, result)
        assertTrue("the read that saw a profile change is never used to decide", clock.pauses.isEmpty())
    }

    @Test fun `the wait keeps its start when the shell asks again for the same link`() = runBlocking {
        val clock = Clock()
        var allowedPauses = 5
        val gate = VortXLinkGate(now = { clock.now }, pause = { ms ->
            if (allowedPauses-- == 0) throw CancellationException("the shell's effect restarted")
            clock.pause(ms)
        }, log = {})
        try {
            gate.admit(event, isKids = { true }) { KidsContinueWatching.NOT_LOADED }
            fail("the first ask was cancelled")
        } catch (_: CancellationException) {
        }
        val pausesBefore = clock.pauses.size
        allowedPauses = Int.MAX_VALUE
        val result = gate.admit(event, isKids = { true }) { KidsContinueWatching.NOT_LOADED }
        assertEquals(VortXDeepLinks.Admission.DROP, result)
        assertEquals(VortXLinkGate.HOLD_LIMIT_MS, clock.now)
        assertEquals(5, clock.pauses.size - pausesBefore)
    }

    @Test fun `a newer link starts its own wait`() = runBlocking {
        val clock = Clock()
        val gate = gate(clock)
        assertEquals(VortXDeepLinks.Admission.DROP, gate.admit(event, isKids = { true }) { KidsContinueWatching.NOT_LOADED })
        val newer = VortXDeepLinkEvent(link.copy(id = "tt2"), sequence = 8)
        var reads = 0
        val result = gate.admit(newer, isKids = { true }) {
            reads++
            if (reads < 3) KidsContinueWatching.NOT_LOADED else KidsContinueWatching(loaded = true, contains = true)
        }
        assertEquals(VortXDeepLinks.Admission.OPEN, result)
    }

    // ---- What a Kids profile's own Continue Watching says ----

    private val owner = ContinueWatchingOwner("kid", "account-1", "principal-1", usesEngineHistory = true, revision = 4)
    private fun item(type: MediaType, id: String) = MetaItem(id = id, type = type, name = id)
    private fun list(vararg items: MetaItem) = ContinueWatchingSnapshot(owner, items.toList())

    private fun read(
        active: () -> String? = { "kid" },
        needsPicker: () -> Boolean = { false },
        currentOwner: () -> ContinueWatchingOwner = { owner },
        snapshot: suspend (ContinueWatchingOwner) -> Result<ContinueWatchingSnapshot> = { Result.success(list(item(MediaType.SERIES, "tt1"))) },
    ) = runBlocking { readKidsContinueWatching(link, active, needsPicker, currentOwner, snapshot) }

    @Test fun `the active Kids profile's own list holds the linked title`() {
        assertEquals(KidsContinueWatching(loaded = true, contains = true), read())
    }

    @Test fun `a title of the other type with the same id is not the linked title`() {
        assertEquals(KidsContinueWatching(loaded = true, contains = false),
            read(snapshot = { Result.success(list(item(MediaType.MOVIE, "tt1"), item(MediaType.SERIES, "tt9"))) }))
    }

    @Test fun `an empty list has not loaded yet`() {
        assertEquals(KidsContinueWatching.NOT_LOADED, read(snapshot = { Result.success(list()) }))
    }

    @Test fun `a failed read has not loaded`() {
        assertEquals(KidsContinueWatching.NOT_LOADED, read(snapshot = { Result.failure(IllegalStateException("not ready")) }))
        assertEquals(KidsContinueWatching.NOT_LOADED, read(snapshot = { throw IllegalStateException("engine gone") }))
    }

    @Test fun `a list that belongs to another profile or owner is never read as this profile's`() {
        assertEquals(KidsContinueWatching.NOT_LOADED, read(active = { "someone-else" }))
        assertEquals(KidsContinueWatching.NOT_LOADED, read(active = { null }))
        assertEquals(KidsContinueWatching.NOT_LOADED, read(snapshot = {
            Result.success(ContinueWatchingSnapshot(owner.copy(revision = 5), listOf(item(MediaType.SERIES, "tt1"))))
        }))
    }

    @Test fun `an owner the engine could not name is never read`() {
        val echo: suspend (ContinueWatchingOwner) -> Result<ContinueWatchingSnapshot> =
            { Result.success(ContinueWatchingSnapshot(it, listOf(item(MediaType.SERIES, "tt1")))) }
        assertEquals(KidsContinueWatching.NOT_LOADED, read(currentOwner = { owner.copy(principal = "unavailable") }, snapshot = echo))
        assertEquals(KidsContinueWatching.NOT_LOADED, read(currentOwner = { owner.copy(accountSlot = "") }, snapshot = echo))
    }

    @Test fun `a picker still owed means the list has not loaded`() {
        assertEquals(KidsContinueWatching.NOT_LOADED, read(needsPicker = { true }))
    }

    @Test fun `a profile or owner change during the read throws the read away`() {
        var profile = "kid"
        assertEquals(KidsContinueWatching.NOT_LOADED, read(active = { profile }, snapshot = {
            profile = "kid-two"
            Result.success(list(item(MediaType.SERIES, "tt1")))
        }))
        var current = owner
        assertEquals(KidsContinueWatching.NOT_LOADED, read(currentOwner = { current }, snapshot = {
            current = owner.copy(revision = 9)
            Result.success(list(item(MediaType.SERIES, "tt1")))
        }))
    }

    @Test fun `cancelling the read is never mistaken for a list that has not loaded`() {
        try {
            read(snapshot = { throw CancellationException("left the screen") })
            fail("cancellation must reach the caller")
        } catch (_: CancellationException) {
        }
    }
}
