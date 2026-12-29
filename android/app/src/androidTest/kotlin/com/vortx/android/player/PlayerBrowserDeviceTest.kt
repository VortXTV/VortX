package com.vortx.android.player

import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.LayoutDirection
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.episodes.EpisodeChoiceSnapshot
import com.vortx.android.ui.prefs.PosterStylePreferences
import com.vortx.android.ui.theme.LocalReducedMotion
import kotlinx.coroutines.CompletableDeferred
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PlayerBrowserDeviceTest {
    @get:Rule val compose = createComposeRule()

    private val show = MetaDetail(
        "local", MediaType.SERIES, "Test series", videos = (1..30).map { i ->
            val season = 1 + (i - 1) / 10
            val number = 1 + (i - 1) % 10
            Episode("item-$i", "Hidden title", season, number, overview = "Preview $i has five words and a twist")
        },
    )
    private val index = PlayerBrowseIndex.build(show, "item-10", null, null)
    private val first = MetaItem("tt123456", MediaType.MOVIE, "First movie")
    private val second = MetaItem("tt234567", MediaType.MOVIE, "Second movie")
    private val similar = MetaItem("tt345678", MediaType.MOVIE, "Related movie")
    private val titles = PlayerBrowseTitles(null, listOf(similar), false)
    private var played: String? = null
    private var opened: String? = null
    private var closing = false
    private var admitted = true

    private fun mount(
        tv: Boolean = false,
        movie: Boolean = false,
        extras: PlayerBrowseTitles = titles,
        episodes: PlayerBrowseIndex = index,
        order: PlayerSavedOrder? = null,
        landscape: Boolean = false,
        reducedMotion: Boolean = false,
        rtl: Boolean = false,
        filters: EpisodeChoiceSnapshot? = null,
        mini: PlayerMini? = null,
        episodeAccess: () -> Any? = { ProfileStore.shared.preparedPlaybackChanges.value },
    ) {
        val detail = if (movie) show.copy(type = MediaType.MOVIE, videos = emptyList()) else show
        var showing by mutableStateOf(true)
        compose.setContent {
            CompositionLocalProvider(
                LocalReducedMotion provides reducedMotion,
                LocalLayoutDirection provides if (rtl) LayoutDirection.Rtl else LayoutDirection.Ltr,
            ) {
                if (showing) PlayerBrowseDrawer(
                    detail, if (movie) PlayerBrowseIndex(emptyList(), null, 0) else episodes, extras, emptyMap(),
                    null, true, tv, Color.Yellow, { admitted }, { played = it.id }, { opened = it.id },
                    { closing = true; showing = false }, order, style = PosterStylePreferences.State(landscape = landscape),
                    episodeAccess = episodeAccess, filters = filters, mini = mini,
                )
            }
        }
        compose.waitForIdle()
    }

    private fun press(key: Key) {
        compose.onNode(isDialog()).performKeyInput { pressKey(key) }
        compose.waitForIdle()
    }

    private lateinit var inputMode: InputModeManager

    private fun transport(tv: Boolean): FocusRequester {
        val play = FocusRequester()
        val header = FocusRequester()
        val owner = Any()
        compose.setContent {
            inputMode = LocalInputModeManager.current
            TransportBar(
                scrubOwner = owner, state = PlayerState(durationMs = 30_000L), emberAccent = Color.Yellow,
                onTogglePause = { fail("Playback changed") }, onSeek = { fail("Seek") }, onSeekBy = { fail("Seek") },
                isTvPlayer = tv, tvTransportFocus = play, tvHeaderFocus = header, onBrowse = { opened = "browse" },
            )
        }
        compose.waitForIdle()
        return play
    }

    @Test fun touchTransportOpensFromTheBottomArrow() {
        transport(tv = false)
        compose.onNodeWithContentDescription("Browse episodes and related titles").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals("browse", opened) }
    }

    @Test fun remoteDownFromTransportOpensWithoutPlayingOrSeeking() {
        val play = transport(tv = true)
        compose.onNodeWithContentDescription("Browse episodes and related titles").assertDoesNotExist()
        compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
        compose.runOnIdle { play.requestFocus() }
        compose.onNode(isFocused()).assertIsDisplayed()
        compose.onRoot().performKeyInput { pressKey(Key.DirectionDown) }
        compose.runOnIdle { assertEquals("browse", opened) }
    }

    private fun dock(actions: MutableList<MiniAction>) = PlayerMini(
        requireNotNull(miniPlayerLayout(300, 360)),
        MiniPlayerVisit({ admitted }, { actions.add(MiniAction.TOGGLE) },
            { actions.add(MiniAction.RESTORE) }, { actions.add(MiniAction.CLOSE) }),
        paused = true,
    )

    @Test fun miniTouchRestoresWithoutStartingAPausedTitle() {
        val actions = mutableListOf<MiniAction>()
        mount(mini = dock(actions), reducedMotion = true)
        compose.onNodeWithContentDescription("Play").assertIsDisplayed()
        compose.onNodeWithContentDescription("Close player").assertIsDisplayed()
        compose.onNodeWithContentDescription("Restore player").assertIsDisplayed().performClick()
        compose.runOnIdle { assertEquals(listOf(MiniAction.RESTORE), actions); assertNull(played) }
    }

    @Test fun remoteCanToggleAndCloseTheMiniPlayerWithoutSelectingAnEpisode() {
        val actions = mutableListOf<MiniAction>()
        mount(tv = true, mini = dock(actions), reducedMotion = true)
        press(Key.DirectionUp)
        compose.onNodeWithContentDescription("Restore player").assertIsSelected()
        press(Key.DirectionLeft)
        press(Key.DirectionCenter)
        press(Key.DirectionRight)
        press(Key.DirectionRight)
        compose.onNodeWithContentDescription("Close player").assertIsSelected()
        press(Key.DirectionCenter)
        compose.runOnIdle {
            assertEquals(listOf(MiniAction.TOGGLE, MiniAction.CLOSE), actions)
            assertNull(played)
            assertNull(opened)
        }
    }

    @Test fun finaleCanLeadTheRowAndStillMoveBack() {
        mount(tv = true, episodes = PlayerBrowseIndex.build(show, "item-29", null, null))
        val heading = compose.onNodeWithText("Episodes").getUnclippedBoundsInRoot()
        val last = compose.onNodeWithText("S3 E10", useUnmergedTree = true).assertIsDisplayed()
        assertEquals(heading.left.value, last.getUnclippedBoundsInRoot().left.value, 1f)
        compose.onNodeWithText("Preview 30 has five words…").assertIsDisplayed()
        press(Key.DirectionLeft)
        compose.onNodeWithText("Preview 29 has five words…").assertIsDisplayed()
        compose.onNodeWithText("Preview 30 has five words…").assertDoesNotExist()
        assertNull(played)
    }

    @Test fun rtlRemoteMovesRightToThePreviousEpisodeWithoutPlaying() {
        mount(tv = true, episodes = PlayerBrowseIndex.build(show, "item-29", null, null), rtl = true, reducedMotion = true)
        compose.onNodeWithText("Preview 30 has five words…").assertIsDisplayed()
        press(Key.DirectionRight)
        compose.onNodeWithText("Preview 29 has five words…").assertIsDisplayed()
        compose.onNodeWithText("Preview 30 has five words…").assertDoesNotExist()
        assertNull(played)
    }

    @Test fun touchRevealsOnlyTheTappedEpisodeBeforePlay() {
        mount()
        compose.onNodeWithText("S2 E1").assertIsDisplayed()
        compose.onNodeWithText("S1 E10").assertIsNotDisplayed()
        compose.onNodeWithText("Preview 11 has five words…").assertDoesNotExist()
        compose.onNodeWithText("S2 E1").performClick()
        compose.onNodeWithText("Preview 11 has five words…").assertIsDisplayed()
        assertNull(played)
        compose.onNodeWithText("S2 E2").performClick()
        compose.onNodeWithText("Preview 11 has five words…").assertDoesNotExist()
        compose.onNodeWithText("Preview 12 has five words…").assertIsDisplayed()
        assertNull(played)
        compose.onNodeWithText("S2 E2").performClick()
        compose.runOnIdle { assertTrue(closing); assertEquals("item-12", played) }
    }

    @Test fun remoteLeftRightDownReconcealsAndSeasonJumpIsNotPlay() {
        mount(tv = true)
        compose.onNodeWithText("S1 E10").assertIsNotDisplayed()
        compose.onNodeWithText("Preview 11 has five words…").assertIsDisplayed()
        press(Key.DirectionLeft)
        compose.onNodeWithText("S1 E10").assertIsDisplayed()
        compose.onNodeWithText("Preview 11 has five words…").assertDoesNotExist()
        press(Key.DirectionRight)
        press(Key.DirectionDown)
        compose.onNodeWithText("Season 2").assertIsDisplayed()
        compose.onNodeWithText("Preview 11 has five words…").assertDoesNotExist()
        press(Key.DirectionRight)
        press(Key.DirectionCenter)
        compose.onNodeWithText("Preview 21 has five words…").assertIsDisplayed()
        assertNull(played)
        press(Key.DirectionUp)
        compose.runOnIdle { assertTrue(closing); assertNull(played) }
    }

    @Test fun aMissingViewerBookKeepsSearchAndSortingButDisablesShuffle() {
        mount()
        compose.onNodeWithText("Find episode").performClick()
        compose.onNode(hasSetTextAction()).assertExists()
        compose.onNodeWithText("Shuffle").assertDoesNotExist()
        compose.onNodeWithText("First to last").assertExists()
    }

    @Test fun sortingAndShufflingInTheDrawerRequireASeparateEpisodePress() {
        mount(filters = EpisodeChoiceSnapshot(null, true) { admitted })
        compose.onNodeWithText("Find episode").performClick()
        compose.onNode(hasScrollToIndexAction() and hasAnyDescendant(hasText("Shuffle")))
            .performScrollToNode(hasText("Last to first"))
        compose.onNodeWithText("Last to first").performClick()
        compose.waitUntil(5000) {
            compose.onAllNodesWithText("S2 E10 · Preview hidden").fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithText("S2 E10 · Preview hidden").assertIsDisplayed()
        compose.onNode(hasScrollToIndexAction() and hasAnyDescendant(hasText("Last to first")))
            .performScrollToIndex(0)
        compose.onNodeWithText("Shuffle").performClick()
        compose.onNode(hasText("Season 2") and hasAnySibling(hasText("Whole show"))).performScrollTo().performClick()
        compose.onNodeWithText("Pick").performScrollTo().performClick()
        compose.onNodeWithText("Go to episode").performScrollTo().performClick()
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
        compose.runOnIdle { assertNull(played); assertFalse(closing) }
    }

    @Test fun finderJumpsWithoutPlayingOrExposingHiddenTextOnTouch() {
        mount()
        compose.onNodeWithText("Find episode").assertIsDisplayed().performClick()
        val field = compose.onNode(hasSetTextAction())
        field.performTextInput("twist")
        compose.waitUntil(5000) {
            compose.onAllNodesWithText("No matching episodes", substring = true).fetchSemanticsNodes().isNotEmpty()
        }
        compose.onNodeWithContentDescription("Clear episode search").performClick()
        field.performTextInput("S03E008")
        val target = compose.onNodeWithText("S3 E8 · Preview hidden")
        target.assertIsDisplayed().performClick()
        compose.onNodeWithText("S3 E8").assertIsDisplayed()
        compose.onNodeWithText("Preview 28 has five words…").assertDoesNotExist()
        compose.runOnIdle { assertNull(played); assertFalse(closing) }
        compose.onNodeWithText("S3 E8").performClick()
        compose.onNodeWithText("Preview 28 has five words…").assertIsDisplayed()
        compose.onNodeWithText("S3 E8").performClick()
        compose.runOnIdle { assertEquals("item-28", played) }
    }

    @Test fun remoteFinderEscapeRestoresTheDrawerAndAStalePickCannotPlay() {
        mount(tv = true)
        press(Key.DirectionDown)
        press(Key.DirectionDown)
        compose.onNodeWithText("Find episode").assertIsDisplayed()
        press(Key.DirectionCenter)
        compose.onNode(hasSetTextAction()).performKeyInput { pressKey(Key.Escape) }
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
        compose.runOnIdle { assertNull(played); assertFalse(closing) }
        press(Key.DirectionCenter)
        compose.onNode(hasSetTextAction()).performTextInput("#8")
        compose.waitUntil(5000) {
            compose.onAllNodesWithText("S2 E8 · Preview hidden").fetchSemanticsNodes().isNotEmpty()
        }
        compose.runOnIdle { admitted = false }
        compose.onNodeWithText("S2 E8 · Preview hidden").performClick()
        compose.runOnIdle { assertNull(played); assertFalse(closing) }
    }

    @Test fun draggingAfterRevealDoesNotRevealTheNewLeadingEpisode() {
        mount()
        compose.onNodeWithText("S2 E1").performClick()
        compose.onNodeWithText("Preview 11 has five words…").assertIsDisplayed()
        compose.onNodeWithText("S2 E1").performTouchInput { swipeLeft() }
        compose.waitForIdle()
        compose.onAllNodesWithText("has five words", substring = true).assertCountEquals(0)
        compose.runOnIdle { assertNull(played) }
    }

    @Test fun staleOwnerCannotPlayOrOpenRelatedTitle() {
        mount(tv = true)
        admitted = false
        press(Key.DirectionCenter)
        assertNull(played)
        press(Key.DirectionDown)
        press(Key.DirectionDown)
        press(Key.DirectionDown)
        compose.onNodeWithText(similar.name).assertIsDisplayed()
        press(Key.DirectionCenter)
        compose.runOnIdle { assertNull(opened); assertFalse(closing) }
    }

    @Test fun collectionOpensDetails() {
        val collection = CollectionClient.MovieCollection(1, "Two movies", listOf(first, second), first.id)
        mount(tv = true, movie = true, extras = titles.copy(collection = collection))
        compose.onNodeWithText("Two movies").assertIsDisplayed()
        press(Key.DirectionRight)
        press(Key.DirectionCenter)
        compose.runOnIdle { assertEquals(second.id, opened); assertNull(played) }
    }

    @Test fun unnamedCollectionStillHasAVisibleHeading() {
        val collection = CollectionClient.MovieCollection(1, "   ", listOf(first, second), first.id)
        mount(tv = true, movie = true, extras = titles.copy(collection = collection))
        compose.onNodeWithText(CollectionClient.collectionRowTitle("")).assertIsDisplayed()
        press(Key.DirectionRight)
        press(Key.DirectionCenter)
        compose.runOnIdle { assertEquals(second.id, opened); assertNull(played) }
    }

    @Test fun savedMovieOpensTheExactOriginalIdWithoutResolvingIt() {
        val saved = second.copy(id = "tmdb:movie:19")
        val collection = CollectionClient.MovieCollection(0, "Saved movies", listOf(first, saved), first.id)
        val order = PlayerSavedOrder(collection, { true }) { true }
        mount(movie = true, extras = order.overlay(titles, null), order = order)
        compose.onNodeWithText(saved.name).performClick()
        compose.runOnIdle { assertEquals(saved.id, opened); assertNull(played) }
    }

    @Test fun movingFocusCancelsLateSavedChoice() {
        val gate = CompletableDeferred<Boolean>()
        val collection = CollectionClient.MovieCollection(0, "Saved movies", listOf(first, second), first.id)
        val order = PlayerSavedOrder(collection, { true }) { gate.await() }
        mount(tv = true, movie = true, extras = order.overlay(titles, null), order = order)
        press(Key.DirectionRight)
        press(Key.DirectionCenter)
        press(Key.DirectionLeft)
        press(Key.DirectionRight)
        gate.complete(true)
        compose.runOnIdle { assertNull(opened); assertFalse(closing) }
        press(Key.DirectionCenter)
        compose.runOnIdle { assertEquals(second.id, opened) }
    }

    @Test fun widePreferenceAppliesToBothMovieRowsEvenWithoutArtwork() {
        val collection = CollectionClient.MovieCollection(1, "Two movies", listOf(first, second), first.id)
        mount(tv = true, movie = true, extras = titles.copy(collection = collection), landscape = true)
        val heading = compose.onNodeWithText("Two movies").getUnclippedBoundsInRoot()
        val part = compose.onNodeWithText(second.name).getUnclippedBoundsInRoot()
        assertEquals(heading.left.value, part.left.value, 1f)
        assertTrue(part.right - part.left > part.bottom - part.top)
        press(Key.DirectionDown)
        val card = compose.onNodeWithText(similar.name).getUnclippedBoundsInRoot()
        assertTrue(card.right - card.left > card.bottom - card.top)
        assertNull(opened)
    }

    @Test fun selectingTheAnchoredSeasonStillRevealsTheEpisodeRow() {
        mount()
        compose.onNode(hasScrollToIndexAction() and hasAnyDescendant(hasText("Episodes"))).performScrollToIndex(1)
        compose.onNodeWithText("Season 2").performClick()
        compose.onNodeWithText("Episodes").assertIsDisplayed()
        compose.onNodeWithText("S2 E1").assertIsDisplayed()
        compose.onNodeWithText("Preview 11 has five words…").assertDoesNotExist()
        compose.runOnIdle { assertNull(played) }
    }

    @Test fun missingEpisodeAccessBlocksRevealAndFinder() {
        mount(episodeAccess = { null })
        compose.onNodeWithText("S2 E1").performClick()
        compose.onNodeWithText("Preview 11 has five words…").assertDoesNotExist()
        compose.onNodeWithText("Find episode").performClick()
        compose.onNode(hasSetTextAction()).assertDoesNotExist()
        compose.runOnIdle { assertNull(played); assertFalse(closing) }
    }

    @Test fun aRevokedOwnerCannotPlayDuringTheExitTransition() {
        mount(tv = true)
        compose.mainClock.autoAdvance = false
        press(Key.DirectionCenter)
        compose.mainClock.advanceTimeBy(48L)
        compose.runOnIdle { assertNull(played); admitted = false }
        compose.mainClock.advanceTimeBy(400L)
        compose.runOnIdle { assertTrue(closing); assertNull(played) }
    }

    @Test fun closeFinishesAfterTheExitAndDoesNotAcceptAnotherSelection() {
        mount(tv = true)
        compose.mainClock.autoAdvance = false
        press(Key.DirectionUp)
        compose.mainClock.advanceTimeBy(48L)
        assertFalse(closing)
        press(Key.DirectionCenter)
        compose.mainClock.advanceTimeBy(400L)
        compose.runOnIdle { assertTrue(closing); assertNull(played) }
    }

    @Test fun reducedMotionDismissalNeedsNoAnimationFrames() {
        mount(tv = true, reducedMotion = true)
        compose.mainClock.autoAdvance = false
        press(Key.DirectionUp)
        compose.mainClock.advanceTimeByFrame()
        compose.runOnIdle { assertTrue(closing) }
    }

    @Test fun relatedMovieShowsItsTmdbScoreOnTelevision() {
        val movie = similar.copy(id = "tmdb:123")
        mount(tv = true, movie = true, landscape = true,
            extras = titles.copy(related = listOf(movie), relatedTmdb = mapOf(movie.id to 81)))
        compose.onNodeWithContentDescription("Ratings: TMDB 81%", useUnmergedTree = true).assertIsDisplayed()
        press(Key.DirectionUp)
        compose.runOnIdle { assertTrue(closing); assertNull(opened) }
    }

    @Test fun relatedMovieShowsItsImdbScoreOnTouch() {
        mount(movie = true, extras = titles.copy(related = listOf(similar.copy(imdbRating = "8.3"))))
        compose.onNodeWithContentDescription("Ratings: IMDb 8.3", useUnmergedTree = true).assertIsDisplayed()
        compose.onNodeWithText(similar.name).performClick()
        compose.runOnIdle { assertEquals(similar.id, opened) }
    }

    @Test fun standaloneFilmHasOnlySimilarTitles() {
        mount(movie = true)
        compose.onNodeWithText("Episodes").assertDoesNotExist()
        compose.onNodeWithText("Seasons").assertDoesNotExist()
        compose.onNodeWithText("More like this").assertIsDisplayed()
        compose.onNodeWithText(similar.name).performClick()
        compose.runOnIdle { assertEquals(similar.id, opened); assertNull(played) }
    }
}
