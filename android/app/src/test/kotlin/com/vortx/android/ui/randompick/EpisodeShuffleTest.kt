package com.vortx.android.ui.randompick

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.ui.episodes.EpisodeChoiceSnapshot
import com.vortx.android.ui.episodes.shuffleExclusionsOrNull
import java.time.Instant
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class EpisodeShuffleTest {
    private val now = Instant.parse("2026-03-01T10:00:00Z")
    private val rows = (1..6).map { Episode("e$it", "Plot $it", if (it < 5) 1 else 2, it) }
    private val profile = MetaDetail("tt123", MediaType.SERIES, "Series", videos = rows,
        watchedVideoIds = setOf("e2", "e4", "e5"))

    @Test fun scopesDoNotExpandWhenEverythingIsWatchedOrFiltered() {
        val unseen = EpisodeShuffleOptions(1, avoidRepeats = true)
        assertEquals(listOf("e1", "e3"), unseen.candidates(profile, now).map { it.id })
        assertEquals(listOf("e1", "e3", "e6"), unseen.copy(season = null).candidates(profile, now).map { it.id })
        assertTrue(unseen.candidates(profile, now, setOf("e1", "e3")).isEmpty())
        assertTrue(unseen.copy(season = 0).candidates(profile, now).isEmpty())
        assertTrue(unseen.candidates(profile.copy(watchedVideoIds = rows.map { it.id }.toSet()), now).isEmpty())
        assertEquals(rows.take(4), unseen.copy(avoidRepeats = false).candidates(profile, now))
    }

    @Test fun drawsCycleWithoutReplacementAndPreferAlternativesToTheCurrentAndLastPick() {
        val bag = EpisodeShuffleBag()
        val pool = rows.take(4)
        val drawn = List(8) { bag.draw(pool, "e1", true) { 0 }?.id }
        assertEquals(listOf("e2", "e3", "e4", "e1", "e2", "e3", "e4", "e1"), drawn)
        assertEquals("e2", bag.draw(pool.take(2), "e1", false) { 0 }?.id)
        assertEquals("e1", bag.draw(pool.take(2), "e1", false) { 0 }?.id)
        assertSame(rows.first(), bag.draw(pool.take(1), "e1", true) { 0 })
        assertNull(bag.draw(emptyList(), null, true) { error("No random draw") })
    }

    @Test fun twoEpisodeRedrawNeverStallsOnTheOnlyAlternativeToResume() {
        val bag = EpisodeShuffleBag()
        val drawn = List(4) { bag.draw(rows.take(2), "e1", true) { 0 }?.id }
        assertEquals(listOf("e2", "e1", "e2", "e1"), drawn)
    }

    @Test fun repeatedDrawsUseTheAdmittedViewerAndRecheckNewWatchMarksBeforeEveryAction() = runTest {
        var live = profile
        var owner = "viewer-1"
        var accepted = 0
        val model = RandomEpisodePickModel(this, { owner }, { live }, { null }, { now }, { 0 })
        val filter = EpisodeShuffleOptions(avoidRepeats = true)
        model.configure(filter)
        val selected = mutableListOf<String?>()
        repeat(4) {
            model.pick()
            runCurrent()
            selected += model.state.value.episode?.id
        }
        assertEquals(listOf("e1", "e3", "e6", "e1"), selected)
        live = profile.copy(watchedVideoIds = profile.watchedVideoIds + "e1")
        model.forAction { _, _, _ -> accepted++ }
        runCurrent()
        assertEquals(RandomEpisodePickNotice.PICK_UNAVAILABLE, model.state.value.notice)
        assertEquals(0, accepted)
        owner = "viewer-2"
        live = profile
        model.configure(filter)
        model.pick()
        runCurrent()
        assertEquals("e1", model.state.value.episode?.id)
    }

    @Test fun aChangedViewerFilterRetiresLatePreviewsAndPreviouslyRenderedOpenOrPlay() = runTest {
        var current = true
        val deferred = CompletableDeferred<MetaDetail>()
        val model = RandomEpisodePickModel(this, { "viewer" }, { deferred.await() }, { null }, { now }, { 0 })
        model.pick(setOf("e1")) { current }
        runCurrent()
        current = false
        deferred.complete(profile)
        runCurrent()
        assertNull(model.state.value.episode)
        assertFalse(model.state.value.loading)
        current = true
        model.pick(setOf("e1")) { current }
        runCurrent()
        assertEquals("e2", model.state.value.episode?.id)
        current = false
        model.forAction { _, _, _ -> fail("Stale preview") }
        runCurrent()
        assertNull(model.state.value.episode)
        assertEquals(RandomEpisodePickNotice.PICK_UNAVAILABLE, model.state.value.notice)
        model.pick()
        runCurrent()
        model.configure(EpisodeShuffleOptions(2))
        model.forAction { _, _, _ -> fail("Changed scope") }
        assertNull(model.state.value.episode)
    }

    @Test fun unavailablePendingOrRevokedPersonalChoicesNeverBecomeAnUnfilteredPick() {
        var current = true
        val unavailable: EpisodeChoiceSnapshot? = null
        val loading = EpisodeChoiceSnapshot(null, false) { current }
        val ready = EpisodeChoiceSnapshot(null, true) { current }
        assertNull(unavailable.shuffleExclusionsOrNull())
        assertNull(loading.shuffleExclusionsOrNull())
        assertEquals(emptySet<String>(), ready.shuffleExclusionsOrNull())
        current = false
        assertNull(ready.shuffleExclusionsOrNull())
    }
}
