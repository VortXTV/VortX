package com.vortx.android.mediaserver

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class JellyfinWatchSyncTest {
    private var live = true
    private var local = JellyfinWatchMark(false)
    private var remote = JellyfinWatchMark(false)
    private val writes = mutableListOf<String>()
    private var afterRead: () -> Unit = {}
    private var acknowledged = true

    private suspend fun sync(previous: Boolean?) = JellyfinWatchSync.reconcile(
        previous, { live }, { local }, { remote.also { afterRead() } },
        { expected, watched ->
            check(expected == local)
            writes.add("local:$watched")
            if (acknowledged) local = JellyfinWatchMark(watched)
            true
        },
        { watched ->
            writes.add("remote:$watched")
            if (acknowledged) remote = JellyfinWatchMark(watched)
            true
        },
    )

    @Test fun importsAndExportsChangesWithoutEchoingEvenWhenASecondPlayerPolls() = runBlocking {
        remote = JellyfinWatchMark(true)
        assertEquals(true, sync(null))
        assertEquals(true, sync(true))
        local = JellyfinWatchMark(false)
        assertEquals(false, sync(true))
        local = JellyfinWatchMark(true)
        assertEquals(true, sync(false))
        remote = JellyfinWatchMark(false)
        assertEquals(false, sync(true))
        assertEquals(false, sync(false))
        assertEquals(listOf("local:true", "remote:false", "remote:true", "local:false"), writes)
    }

    @Test fun ambiguousFirstContactNeverErasesAResumeOrAnExistingWatch() = runBlocking {
        local = JellyfinWatchMark(true)
        remote = JellyfinWatchMark(false, 15000)
        assertNull(sync(null))
        assertNull(sync(true))
        assertNull(sync(false))
        remote = JellyfinWatchMark(true)
        local = JellyfinWatchMark(false, 15000)
        assertNull(sync(null))
        assertNull(sync(true))
        assertNull(sync(false))
        assertTrue(writes.isEmpty())
        remote = JellyfinWatchMark(false)
        local = JellyfinWatchMark(true)
        assertEquals(true, sync(null))
        assertEquals(listOf("remote:true"), writes)
    }

    @Test fun ignoresRetiredViewerChangedHistoryAndUnconfirmedWrites() = runBlocking {
        remote = JellyfinWatchMark(true)
        afterRead = { live = false }
        assertNull(sync(false))
        live = true
        afterRead = { local = JellyfinWatchMark(false, 22000) }
        assertNull(sync(false))
        afterRead = { remote = JellyfinWatchMark(false) }
        assertNull(sync(false))
        assertTrue(writes.isEmpty())
        afterRead = {}
        acknowledged = false
        local = JellyfinWatchMark(true)
        assertNull(sync(false))
        assertEquals(listOf("remote:true"), writes)
    }
}
