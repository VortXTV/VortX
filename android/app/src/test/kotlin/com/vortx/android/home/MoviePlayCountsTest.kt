package com.vortx.android.home

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.DurableWatchedPlaybackReceipt
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.data.PlaybackSessionLifecycle
import com.vortx.android.data.PlaybackSessionToken
import com.vortx.android.player.PlaybackProgressCache
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerEpisodeHistoryIdentity
import com.vortx.android.player.PlayerProgressSnapshot
import com.vortx.android.player.PrivatePlaybackSession
import com.vortx.android.ui.tv.TvPlaybackHistorySession
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MoviePlayCountsTest {
    private val storage = mutableMapOf<String, String>()
    private var reads = 0
    private fun memory() = MoviePlayCounts({ reads++; storage[it] }) { key, value ->
        if (value == null) storage.remove(key) else storage[key] = value
    }
    private val store = memory()
    private var active = true
    private val native = ContinueWatchingOwner("viewer", "scope", "account.account", true, 8)
    private fun viewer(epoch: Long = 2, revision: Long = 1, edit: (JSONObject) -> Unit = {}): RecommendationOwner? {
        val link = JSONObject().put("kind", "local_only")
        val profile = JSONObject().put("account", link).put("deleted", false)
            .put("parental", JSONObject().put("kids", false))
        edit(profile)
        val binding = JSONObject().put("account", link).put("revision", revision).put("transactionId", "binding-$revision")
        val state = JSONObject().put("roster", JSONObject().put("profiles", JSONObject().put("viewer", profile)))
            .put("nativeSync", JSONObject().put("accountSlots", JSONObject().put("viewer", JSONObject().put("activeBinding", binding))))
        return RecommendationOwner.capture("account", epoch, "viewer", native, state) { active }
    }
    private val owner = checkNotNull(viewer())
    private val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "Movie.1", "Movie.1", "movie",
        null, null, "Local movie", null, PlaybackContext.Provenance(null, null, false, null, null), 8)
    private val playable = Playable("unused", "Local movie", playbackContext = context, mountIdentity = Any())
    private val movie = MetaItem(context.contentId, MediaType.MOVIE, context.title)
    private val receipt get() = DurableWatchedPlaybackReceipt(context, native)
    private val watched = HomeWatchHistory(setOf(movie.type to movie.id))
    private fun current() = checkNotNull(store.snapshot(owner))
    private fun enable() = assertTrue(store.enable(current(), true))
    private fun capture() = checkNotNull(store.capture(current(), native, playable)).also { completion ->
        val mount = Any()
        for (second in 0L..97L) completion.coverage.sample(mount, frame(second), second * 1000)
    }
    private fun frame(second: Long) = PlayerState(second * 1000, 100_000,
        startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
    private fun complete() = assertTrue(capture().accept(receipt))

    @Test fun onlyDistinctCommittedMovieSessionsCountAndOnlyRepeatsRender() {
        assertFalse(current().enabled)
        assertNull(store.capture(current(), native, playable))
        assertTrue(storage.isEmpty())
        enable()
        assertNull(current().projection(watched, HomeWatchedVisibility.SHOW).count(movie))
        val once = capture()
        assertTrue(once.accept(receipt))
        assertFalse(once.accept(receipt))
        assertNull(current().projection(watched, HomeWatchedVisibility.SHOW).count(movie))
        complete()
        val loaded = checkNotNull(memory().snapshot(owner))
        val projected = loaded.projection(watched, HomeWatchedVisibility.DIM)
        val before = reads
        repeat(250) { assertEquals(2, projected.count(movie)) }
        assertEquals(before, reads)
        assertNull(projected.count(movie.copy(id = "movie.1")))
        assertNull(projected.count(movie.copy(type = MediaType.SERIES)))
        assertNull(projected.count(movie.copy(inferredEditorialType = true)))
        assertNull(projected.count(movie.copy(serverTitleOnly = true)))
        assertNull(projected.count(movie.copy(progress = 0.3f)))
        assertNull(projected.count(movie.copy(resumeSeconds = 2.0)))
        assertNull(loaded.projection(HomeWatchHistory(), HomeWatchedVisibility.SHOW).count(movie))
        assertNull(loaded.projection(watched, HomeWatchedVisibility.HIDE).count(movie))
        assertFalse(listOf("Movie.1", "viewer", "Local movie", "unused", "scope").any { storage.toString().contains(it) })
    }

    @Test fun importedTotalsMarksProgressAndRewindsAreNeverEvidenceForAPlay() {
        val row = JSONObject().put("metaId", movie.id).put("type", "movie").put("updatedAt", 1400L)
            .put("timesWatched", 950).put("watched", true).put("offsetMs", 0L).put("durationMs", 0L)
        val source = JSONObject().put("continueWatching", org.json.JSONArray())
            .put("history", org.json.JSONArray().put(row).put(row))
        enable()
        fun displayed() = current().projection(HomeWatchHistory.from(source), HomeWatchedVisibility.SHOW).count(movie)
        assertNull(displayed())
        complete()
        assertNull(displayed())
        complete()
        assertEquals(2, displayed())
        source.getJSONArray("history").put(JSONObject(row.toString()).put("updatedAt", 1500L).put("watched", false))
        assertNull(displayed())
        source.put("history", org.json.JSONArray().put(row))
        source.getJSONArray("continueWatching").put(row)
        assertNull(displayed())
    }

    @Test fun staleOrAmbiguousProofCannotAttributeAnotherPlay() {
        enable()
        for (invalid in listOf(playable.copy(privateSession = checkNotNull(PrivatePlaybackSession.capture { true })),
            playable.copy(isTrailer = true), playable.copy(isLive = true), playable.copy(playbackContext = null),
            playable.copy(playbackContext = context.copy(type = "series")), playable.copy(playbackContext = context.copy(episode = 1)),
            playable.copy(playbackContext = context.copy(videoId = "Movie.1:1:1")),
            playable.copy(playbackContext = context.copy(nativeSessionRevision = 7)),
            playable.copy(playbackContext = context.copy(owner = PlaybackContext.Owner("other", true))))) {
            assertNull(store.capture(current(), native, invalid))
        }
        assertNull(store.capture(current(), native.copy(revision = 9), playable))
        assertFalse(capture().accept(receipt.copy(owner = native.copy(revision = 9))))
        assertFalse(capture().accept(receipt.copy(context = context.copy(videoId = "another"))))
        val pending = capture()
        val lease = current()
        active = false
        assertNull(store.snapshot(owner))
        assertFalse(pending.accept(receipt))
        assertFalse(store.enable(lease, false))
        active = true
        complete()
        assertNull(current().projection(watched, HomeWatchedVisibility.SHOW).count(movie))
    }

    @Test fun consentAndCountsAreRetiredOnDisableDeletionOrReplacement() {
        assertNull(viewer { it.getJSONObject("parental").put("kids", true) })
        assertNull(viewer { it.getJSONObject("parental").put("maturityCeiling", "PG") })
        assertNull(viewer { it.put("deleted", true) })
        enable()
        complete()
        complete()
        val delayed = capture()
        val before = current()
        val projection = before.projection(watched, HomeWatchedVisibility.SHOW)
        assertFalse(store.snapshot(viewer(epoch = 3)!!)!!.enabled)
        assertFalse(store.snapshot(viewer(revision = 2)!!)!!.enabled)
        assertTrue(store.enable(before, false))
        assertTrue(storage.isEmpty())
        assertNull(projection.count(movie))
        enable()
        assertFalse(delayed.accept(receipt))
        val later = capture()
        storage["other"] = "unrelated choice"
        store.retain(storage.keys.toList(), emptySet())
        assertFalse(later.accept(receipt))
        assertEquals(mapOf("other" to "unrelated choice"), storage)
        assertFalse(current().enabled)
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun phoneAndTvOnlyAcceptOneReceiptPerBoundHistoryHandle() = runTest {
        enable()
        var generation = 0L
        var published = 0
        var committed = false
        val lifecycle = PlaybackSessionLifecycle(this,
            beginSession = { bound, account ->
                assertEquals(context, bound)
                assertEquals(native, account)
                PlaybackSessionToken(++generation)
            }, reportSession = { _, _, _ -> },
            endSession = { _, _, _ -> receipt.takeIf { committed } })
        val point = PlayerProgressSnapshot("mounted", 99_000L, 100_000L)
        fun phone() {
            val completion = capture()
            val handle = lifecycle.newHandle()
            lifecycle.begin(handle, context, native)
            val cache = PlaybackProgressCache(lifecycle, handle)
            cache.report(point)
            repeat(2) { cache.end { receipt -> published++; completion.accept(receipt) } }
        }
        fun tv() {
            val completion = capture()
            val history = TvPlaybackHistorySession(PlayerEpisodeHistoryIdentity(playable), lifecycle, native)
            history.begin()
            history.report(point)
            repeat(2) { history.end { receipt -> published++; completion.accept(receipt) } }
        }
        phone()
        tv()
        advanceUntilIdle()
        assertEquals(0, published)
        committed = true
        phone()
        advanceUntilIdle()
        assertNull(current().projection(watched, HomeWatchedVisibility.SHOW).count(movie))
        tv()
        advanceUntilIdle()
        assertEquals(2, published)
        assertEquals(2, current().projection(watched, HomeWatchedVisibility.SHOW).count(movie))
    }

    @Test fun receiptWithoutRenderedCoverageCannotCountASeekToTheTail() {
        enable()
        fun attempt() = checkNotNull(store.capture(current(), native, playable))
        assertFalse(attempt().accept(receipt))
        val mount = Any()
        val skipped = attempt()
        skipped.coverage.sample(mount, frame(0), 0)
        skipped.coverage.sample(mount, frame(98).copy(seekRevision = 1), 1000)
        skipped.coverage.sample(mount, frame(99).copy(seekRevision = 1), 2000)
        assertFalse(skipped.accept(receipt))
        val jump = attempt()
        jump.coverage.sample(mount, frame(0), 0)
        jump.coverage.sample(mount, frame(99), 1000)
        assertFalse(jump.accept(receipt))
        val rewind = attempt()
        repeat(3) { pass ->
            for (s in 0L..49L) rewind.coverage.sample(mount, frame(s).copy(seekRevision = pass.toLong()), (pass * 50L + s) * 1000)
        }
        assertFalse(rewind.accept(receipt))
        for (invalid in listOf<(PlayerState) -> PlayerState>({ it.copy(isPaused = true) },
            { it.copy(hasError = true) }, { it.copy(isBuffering = true) }, { it.copy(seekPending = true) },
            { it.copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE) })) {
            val denied = attempt()
            for (s in 0L..99L) denied.coverage.sample(mount, invalid(frame(s)), s * 1000)
            assertFalse(denied.accept(receipt))
        }
        val replaced = capture()
        replaced.coverage.sample(Any(), frame(99), 100_000L)
        assertFalse(replaced.accept(receipt))
        for (engine in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val watchedHere = attempt()
            for (s in 0L..96L) watchedHere.coverage.sample(mount, frame(s).copy(startupEvidence = engine), s * 500)
            watchedHere.coverage.sample(mount, frame(100).copy(hasEnded = true), 51_000L)
            assertTrue(watchedHere.accept(receipt))
        }
        assertEquals(2, current().projection(watched, HomeWatchedVisibility.SHOW).count(movie))
    }

    @Test fun unrelatedRedrawsDoNotEraseAMovingPlayersIntervals() {
        enable()
        val mount = Any()
        val proof = checkNotNull(store.capture(current(), native, playable))
        for (s in 0L..95L) {
            proof.coverage.sample(mount, frame(s), s * 1000)
            proof.coverage.sample(mount, frame(s), s * 1000 + 900)
        }
        assertTrue(proof.accept(receipt))
    }

    @Test fun damagedLocalRecordsRequireFreshConsentAndNeverDoubleCount() {
        enable()
        complete()
        val key = storage.keys.single()
        val previous = storage.getValue(key)
        storage[key] = previous + "\n" + previous.lineSequence().last()
        assertFalse(current().enabled)
        enable()
        complete()
        assertNull(current().projection(watched, HomeWatchedVisibility.SHOW).count(movie))
    }
}
