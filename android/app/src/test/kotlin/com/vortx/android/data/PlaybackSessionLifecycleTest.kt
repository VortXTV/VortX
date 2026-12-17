package com.vortx.android.data

import com.vortx.android.model.PlaybackContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class PlaybackSessionLifecycleTest {
    @Test
    fun `outgoing end completes before replacement begin`() = runTest {
        val events = mutableListOf<String>()
        val allowEnd = CompletableDeferred<Unit>()
        var generation = 0L
        val lifecycle = PlaybackSessionLifecycle(
            scope = this,
            beginSession = { _, _ ->
                val token = PlaybackSessionToken(++generation)
                events += "begin-${token.generation}"
                token
            },
            reportSession = { _, _, _ -> },
            endSession = { token, _, _ ->
                events += "end-${token.generation}-start"
                allowEnd.await()
                events += "end-${token.generation}-finish"
                null
            },
        )
        val first = lifecycle.newHandle()
        lifecycle.begin(first)
        runCurrent()

        lifecycle.end(first, 1_000L, 10_000L)
        val second = lifecycle.newHandle()
        lifecycle.begin(second)
        runCurrent()
        assertEquals(listOf("begin-1", "end-1-start"), events)

        allowEnd.complete(Unit)
        advanceUntilIdle()
        assertEquals(listOf("begin-1", "end-1-start", "end-1-finish", "begin-2"), events)
    }

    @Test
    fun `progress reaches the engine at most every 20 seconds per session`() = runTest {
        val reported = mutableListOf<Pair<Long, Long>>()
        var generation = 0L
        var clock = 0L
        val lifecycle = PlaybackSessionLifecycle(
            scope = this,
            beginSession = { _, _ -> PlaybackSessionToken(++generation) },
            reportSession = { token, positionMs, _ -> reported += token.generation to positionMs },
            endSession = { _, _, _ -> null },
            nanoClock = { clock },
        )
        val handle = lifecycle.newHandle()
        lifecycle.begin(handle)
        runCurrent()

        lifecycle.report(handle, 5_000L, 100_000L)
        clock += 5_000_000_000L
        lifecycle.report(handle, 10_000L, 100_000L)
        clock += 14_999_999_999L
        lifecycle.report(handle, 15_000L, 100_000L)
        clock += 1L
        lifecycle.report(handle, 25_000L, 100_000L)
        advanceUntilIdle()
        assertEquals(listOf(1L to 5_000L, 1L to 25_000L), reported)

        // A replacement session on the same handle reports at once.
        lifecycle.end(handle, 26_000L, 100_000L)
        lifecycle.begin(handle)
        advanceUntilIdle()
        lifecycle.report(handle, 1_000L, 50_000L)
        advanceUntilIdle()
        assertEquals(listOf(1L to 5_000L, 1L to 25_000L, 2L to 1_000L), reported)
    }

    @Test
    fun `progress rejection retries a fresh sample without hammering storage or losing the normal interval`() = runTest {
        val reported = mutableListOf<Long>()
        var clock = 0L
        val lifecycle = PlaybackSessionLifecycle(
            scope = this,
            beginSession = { _, _ -> PlaybackSessionToken(1L) },
            reportSession = { _, pos, _ ->
                reported += pos
                if (reported.size == 1) throw java.io.IOException("fixture storage full")
            },
            endSession = { _, _, _ -> null },
            nanoClock = { clock },
        )
        val handle = lifecycle.newHandle()
        lifecycle.begin(handle)
        runCurrent()
        fun tick(at: Long) {
            clock = at * 1_000_000L
            lifecycle.report(handle, at, 120_000L)
            runCurrent()
        }
        tick(1_000L)
        tick(1_100L)
        tick(5_999L)
        tick(6_000L)
        tick(25_999L)
        tick(26_000L)
        assertEquals(listOf(1_000L, 6_000L, 26_000L), reported)
    }

    @Test
    fun `repository rejects both samples without fabricating a terminal receipt or two warnings`() = runTest {
        var generation = 0L
        var warnings = 0
        var durable = 0
        val closed = mutableListOf<Long>()
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override suspend fun beginPlaybackSession(context: PlaybackContext?, ownerToken: ContinueWatchingOwner?) =
                Result.success(PlaybackSessionToken(++generation))
            override suspend fun reportProgress(session: PlaybackSessionToken, positionMs: Long, durationMs: Long) =
                Result.failure<Unit>(java.io.IOException("synthetic full store"))
            override suspend fun endPlaybackSessionWithDurableWatchReceipt(
                session: PlaybackSessionToken, positionMs: Long, durationMs: Long,
            ): Result<DurableWatchedPlaybackReceipt?> {
                closed += session.generation
                return Result.failure(java.io.IOException("synthetic final save failure"))
            }
        }
        val lifecycle = PlaybackSessionLifecycle(repo, this) { warnings++ }
        val handle = lifecycle.newHandle()
        lifecycle.begin(handle)
        runCurrent()
        lifecycle.report(handle, 90_000L, 100_000L)
        runCurrent()
        assertEquals(1, warnings)
        lifecycle.end(handle, 94_000L, 100_000L) { durable++ }
        lifecycle.begin(handle)
        runCurrent()
        assertEquals(1, warnings)
        lifecycle.end(handle, 93_000L, 100_000L) { durable++ }
        lifecycle.begin(handle)
        runCurrent()
        assertEquals(2, warnings)
        lifecycle.end(handle, 0L, 0L)
        runCurrent()
        assertEquals(listOf(1L, 2L, 3L), closed)
        assertEquals(0, durable)
        assertEquals(2, warnings)
    }

    @Test
    fun `late failure from prior episode cannot open the gate or warn on its replacement`() = runTest {
        val delayed = CompletableDeferred<Unit>()
        var clock = 0L
        var warnings = 0
        var generation = 0L
        val samples = mutableListOf<Long>()
        val lifecycle = PlaybackSessionLifecycle(
            scope = this,
            beginSession = { _, _ -> PlaybackSessionToken(++generation) },
            reportSession = { token, pos, _ ->
                samples += pos
                if (token.generation == 1L) {
                    delayed.await()
                    throw java.io.IOException("old session")
                }
            },
            endSession = { _, _, _ -> null },
            nanoClock = { clock },
            onSaveUnconfirmed = { warnings++ },
        )
        val handle = lifecycle.newHandle()
        lifecycle.begin(handle)
        runCurrent()
        lifecycle.report(handle, 30_000L, 100_000L)
        runCurrent()
        lifecycle.end(handle, 31_000L, 100_000L)
        lifecycle.begin(handle)
        runCurrent()
        lifecycle.report(handle, 1_000L, 100_000L)
        runCurrent()
        delayed.complete(Unit)
        runCurrent()
        clock += 5_000_000_000L
        lifecycle.report(handle, 6_000L, 100_000L)
        runCurrent()
        assertEquals(listOf(30_000L, 1_000L), samples)
        assertEquals(0, warnings)
    }

    @Test
    fun `repeated rejection warns once until a fresh sample recovers and cancellation stays silent`() = runTest {
        var clock = 0L
        var warnings = 0
        val lifecycle = PlaybackSessionLifecycle(
            scope = this,
            beginSession = { _, _ -> PlaybackSessionToken(1L) },
            reportSession = { _, positionMs, _ ->
                if (positionMs == 36_000L) throw kotlinx.coroutines.CancellationException()
                if (positionMs != 11_000L) throw java.io.IOException("fixture full")
            },
            endSession = { _, _, _ -> throw kotlinx.coroutines.CancellationException() },
            nanoClock = { clock },
            onSaveUnconfirmed = { warnings++ },
        )
        val handle = lifecycle.newHandle()
        lifecycle.begin(handle)
        runCurrent()
        for (sample in listOf(1_000L, 6_000L, 11_000L, 31_000L, 36_000L)) {
            clock = sample * 1_000_000L
            lifecycle.report(handle, sample, 100_000L)
            runCurrent()
            assertEquals(if (sample < 31_000L) 1 else 2, warnings)
        }
        lifecycle.end(handle, 37_000L, 100_000L)
        runCurrent()
        assertEquals(2, warnings)
    }

    @Test
    fun `cancelled or suspended retry does not repeat the warning on a failed final save`() = runTest {
        for (cancel in listOf(true, false)) {
            val pending = CompletableDeferred<Unit>()
            var clock = 0L
            var warnings = 0
            val lifecycle = PlaybackSessionLifecycle(
                scope = this,
                beginSession = { _, _ -> PlaybackSessionToken(1L) },
                reportSession = { _, pos, _ ->
                    if (pos > 1_000L) {
                        if (cancel) throw kotlinx.coroutines.CancellationException()
                        pending.await()
                    }
                    throw java.io.IOException("fixture rejection")
                },
                endSession = { _, _, _ -> throw java.io.IOException("fixture final rejection") },
                nanoClock = { clock },
                onSaveUnconfirmed = { warnings++ },
            )
            val handle = lifecycle.newHandle()
            lifecycle.begin(handle)
            runCurrent()
            lifecycle.report(handle, 1_000L, 100_000L)
            runCurrent()
            clock += 5_000_000_000L
            lifecycle.report(handle, 6_000L, 100_000L)
            runCurrent()
            lifecycle.end(handle, 7_000L, 100_000L)
            runCurrent()
            pending.complete(Unit)
            runCurrent()
            assertEquals(1, warnings)
        }
    }

    @Test
    fun `repository owner replacement suppresses stale periodic and final errors`() = runTest {
        var viewer = fixedOwner(1L)
        val delayed = CompletableDeferred<Unit>()
        var warnings = 0
        var endings = 0
        val replacementBegan = CompletableDeferred<Unit>()
        val repo = object : CatalogRepository by PreviewCatalogRepository(0) {
            override fun continueWatchingOwner() = viewer
            override suspend fun beginPlaybackSession(context: PlaybackContext?, ownerToken: ContinueWatchingOwner?): Result<PlaybackSessionToken> {
                if (ownerToken?.revision == 2L) replacementBegan.complete(Unit)
                return Result.success(PlaybackSessionToken(ownerToken!!.revision))
            }
            override suspend fun reportProgress(session: PlaybackSessionToken, positionMs: Long, durationMs: Long): Result<Unit> {
                delayed.await()
                return Result.failure(IllegalStateException("old viewer"))
            }
            override suspend fun endPlaybackSessionWithDurableWatchReceipt(
                session: PlaybackSessionToken, positionMs: Long, durationMs: Long,
            ): Result<DurableWatchedPlaybackReceipt?> {
                endings++
                return Result.failure(IllegalStateException("old viewer"))
            }
        }
        val lifecycle = PlaybackSessionLifecycle(repo, this) { warnings++ }
        val handle = lifecycle.newHandle()
        lifecycle.begin(handle, ownerToken = viewer)
        runCurrent()
        lifecycle.report(handle, 30_000L, 100_000L)
        runCurrent()
        viewer = fixedOwner(2L)
        delayed.complete(Unit)
        runCurrent()
        lifecycle.end(handle, 31_000L, 100_000L)
        lifecycle.begin(handle, ownerToken = viewer)
        replacementBegan.await()
        assertEquals(0, warnings)
        assertEquals(1, endings)
    }

    @Test
    fun `local context is captured once and later shell changes cannot retarget the session`() = runTest {
        val received = mutableListOf<PlaybackContext?>()
        var generation = 0L
        val lifecycle = PlaybackSessionLifecycle(
            scope = this,
            beginSession = { context, _ ->
                received += context
                PlaybackSessionToken(++generation)
            },
            reportSession = { _, _, _ -> },
            endSession = { _, _, _ -> null },
        )

        val streamedHandle = lifecycle.newHandle()
        lifecycle.begin(streamedHandle)
        runCurrent()

        val localContext = localPlaybackContext("imdb:tt0108778")
        val localHandle = lifecycle.newHandle()
        lifecycle.begin(localHandle, localContext)
        runCurrent()
        assertSame(localContext, received.last())

        // While the local session is live, the resident world moves on: progress + end flow through
        // the token alone (no context re-read), and a LATER play binds its own fresh context instead
        // of touching the running session's identity.
        lifecycle.report(localHandle, 40_000L, 100_000L)
        lifecycle.end(localHandle, 95_000L, 100_000L)

        val nextContext = localPlaybackContext("imdb:tt0114369")
        val nextHandle = lifecycle.newHandle()
        lifecycle.begin(nextHandle, nextContext)
        advanceUntilIdle()

        assertEquals(3, received.size)
        assertNull("streaming begin passes a null context", received.first())
        assertSame(localContext, received[1])
        assertSame(nextContext, received[2])
    }

    @Test
    fun `owner token is captured once alongside context and later begins cannot retarget it`() = runTest {
        val received = mutableListOf<Pair<PlaybackContext?, ContinueWatchingOwner?>>()
        var generation = 0L
        val lifecycle = PlaybackSessionLifecycle(
            scope = this,
            beginSession = { context, ownerToken ->
                received += context to ownerToken
                PlaybackSessionToken(++generation)
            },
            reportSession = { _, _, _ -> },
            endSession = { _, _, _ -> null },
        )

        val localToken = fixedOwner(revision = 1L)
        val localHandle = lifecycle.newHandle()
        lifecycle.begin(localHandle, localPlaybackContext("imdb:tt0108778"), localToken)
        runCurrent()

        // While the session is live, progress/end carry only the bound token; a replacement play then
        // binds its OWN fresh token instead of touching the running session's identity.
        lifecycle.report(localHandle, 40_000L, 100_000L)
        lifecycle.end(localHandle, 95_000L, 100_000L)
        val nextToken = fixedOwner(revision = 2L)
        lifecycle.begin(lifecycle.newHandle(), null, nextToken)
        advanceUntilIdle()

        assertEquals(2, received.size)
        assertEquals(localPlaybackContext("imdb:tt0108778"), received.first().first)
        assertEquals(localToken, received.first().second)
        assertEquals(null, received.last().first)
        assertEquals(nextToken, received.last().second)
    }

    private fun fixedOwner(revision: Long): ContinueWatchingOwner = ContinueWatchingOwner(
        profileId = "owner-profile",
        accountSlot = "primary",
        principal = "principal-a",
        usesEngineHistory = true,
        revision = revision,
    )

    private fun localPlaybackContext(contentId: String): PlaybackContext = PlaybackContext(
        owner = PlaybackContext.Owner("owner-profile", usesEngineHistory = true),
        contentId = contentId,
        videoId = contentId,
        type = "movie",
        season = null,
        episode = null,
        title = "Local Title",
        poster = null,
        provenance = PlaybackContext.Provenance(
            sourceName = null,
            qualityText = null,
            torrentFetched = false,
            debridOwnerIdentity = null,
            debridOwnerGeneration = null,
        ),
    )
}
