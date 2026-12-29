package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.width
import androidx.compose.ui.unit.dp
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.home.CatalogLayout
import com.vortx.android.home.CatalogLayoutStore
import com.vortx.android.home.HomeLayoutAccess
import com.vortx.android.home.HomeLayoutStore
import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeRank
import com.vortx.android.home.HomeRowStyle
import com.vortx.android.home.HomeWatchedVisibility
import com.vortx.android.engine.HomeCataloguePage
import com.vortx.android.engine.HomeGenreRow
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.HomeRowItem
import com.vortx.android.ui.homeRowsWithFolders
import com.vortx.android.ui.homeRowsWithHub
import com.vortx.android.ui.components.BingeCatBrowser
import com.vortx.android.ui.components.CatalogLayoutEditorState
import com.vortx.android.ui.components.HomeLayoutButton
import com.vortx.android.ui.components.HomeLayoutDialogHost
import com.vortx.android.ui.components.HomeFolderButton
import com.vortx.android.ui.components.HomeGenreBoard
import com.vortx.android.ui.components.HomeGenreGrid
import com.vortx.android.ui.components.PosterRail
import com.vortx.android.ui.components.HomeLayoutEditor
import com.vortx.android.ui.theme.VortXTheme
import kotlinx.coroutines.launch
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class HomeLayoutDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val row = CatalogLayoutEditor.Entry("source|movie|a", "Popular", "movie", "Cinema", false, true)
    private val saved = mutableStateOf(HomeLayout())
    private lateinit var inputMode: InputModeManager

    private fun editor(tv: Boolean, entry: CatalogLayoutEditor.Entry = row) {
        compose.setContent {
            inputMode = LocalInputModeManager.current
            VortXTheme {
                HomeLayoutEditor(tv, saved.value, listOf(entry), true, 1, onSave = { saved.value = it; true },
                    onAddons = {}, onImport = {}, onClose = {})
            }
        }
    }

    @Test fun touchCanChangeAndResetWatchOptionsWithoutErasingFolders() {
        saved.value = HomeLayout().group(HomeLayout.bingeCat, "Weekend", listOf(row.localId))
        editor(false)
        for (tag in listOf("watch-hide", "watch-split", "watch-recent")) {
            compose.onNodeWithTag(tag).performScrollTo().performClick()
            compose.waitForIdle()
        }
        compose.runOnIdle {
            assertEquals(HomeWatchedVisibility.HIDE, saved.value.watch.watched)
            assertTrue(saved.value.watch.split && saved.value.watch.recent)
        }
        compose.onNodeWithTag("watch-reset").performScrollTo().performClick()
        compose.runOnIdle {
            assertEquals(HomeLayout().watch, saved.value.watch)
            assertEquals("Weekend", saved.value.folders.single().name)
        }
    }

    @Test fun tvRemoteKeepsFocusOnTheActivatedWatchOption() {
        editor(true)
        compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
        val dim = compose.onNodeWithTag("watch-dim")
        dim.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        compose.waitForIdle()
        dim.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(HomeWatchedVisibility.DIM, saved.value.watch.watched) }
        dim.assertIsFocused()
    }

    @Test fun hostedEditorSurvivesWatchAdmissionAndRetiresWithItsViewer() {
        val viewer = mutableStateOf(HomeLayoutStore.Owner("account", "parent", Any(), Any()))
        val store = HomeLayoutStore({ viewer.value }, { null }) { _, _ -> }
        val showTrigger = mutableStateOf(true)
        compose.setContent {
            inputMode = LocalInputModeManager.current
            val context = LocalContext.current
            val editor = remember {
                val prefs = context.getSharedPreferences("home-dialog-test", 0)
                CatalogLayoutEditorState(CatalogLayoutStore(prefs, prefs) {},
                    PreviewCatalogRepository(0), mutableStateOf(CatalogLayout()))
            }
            LaunchedEffect(editor) { editor.load() }
            val revision = store.revision.collectAsState().value
            val access = remember(viewer.value, revision) { HomeLayoutAccess(store, viewer.value, revision) }
            VortXTheme {
                HomeLayoutDialogHost(access) {
                    // Admission can temporarily remove the entire rail, including its trigger.
                    if (showTrigger.value && revision == 0L) {
                        HomeLayoutButton(true, null, null, Modifier.testTag("open-layout"), existing = editor)
                    } else if (showTrigger.value && revision >= 2L) {
                        HomeLayoutButton(true, null, null, Modifier.testTag("replaced-layout"), existing = editor)
                    }
                }
            }
        }
        // The hosted TV chip is edge-to-edge. Open it through the remote, as for the replacement below.
        enter("open-layout", pinned = true)
        compose.waitUntil(5_000) { compose.onAllNodesWithTag("watch-dim").fetchSemanticsNodes().isNotEmpty() }
        val dim = compose.onNodeWithTag("watch-dim")
        dim.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
        compose.waitForIdle()
        dim.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
        dim.assertIsFocused()
        enter("watch-split")
        compose.runOnIdle {
            val options = store.read(viewer.value).watch
            assertEquals(HomeWatchedVisibility.DIM, options.watched)
            assertTrue(options.split)
            showTrigger.value = false
        }
        enter("watch-hide")
        enter("layout-done", pinned = true)
        compose.onNodeWithTag("layout-list").assertDoesNotExist()
        compose.runOnIdle {
            assertEquals(HomeWatchedVisibility.HIDE, store.read(viewer.value).watch.watched)
            showTrigger.value = true
        }
        compose.waitForIdle()
        val trigger = compose.onNodeWithTag("replaced-layout")
        trigger.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.onNodeWithTag("layout-list").assertExists()
        compose.runOnIdle { viewer.value = viewer.value.copy(access = Any()) }
        compose.onNodeWithTag("layout-list").assertDoesNotExist()
    }

    @Test fun collapsedFolderDefersItsFilteredRailAndTheGridPagesTheSameSelection() {
        val folder = HomeLayout.folderKey("matinee")
        val layout = HomeLayout().group(folder, "Matinee", listOf(row.localId))
        val expanded = mutableStateOf(false)
        val grid = mutableStateOf(false)
        val film = MetaItem("fixture", MediaType.MOVIE, "Second page", serverTitleOnly = true)
        var requests = 0
        val page = HomeGenreRow(row, "None", { true }) {
            requests++
            Result.success(HomeCataloguePage(emptyList(), { true }) {
                requests++
                Result.success(HomeCataloguePage(listOf(film), { true }, null))
            })
        }
        compose.setContent {
            VortXTheme {
                val scope = rememberCoroutineScope()
                val catalog = page.state.collectAsState().value
                val board = HomeGenreBoard(listOf(catalog), mapOf(row.key to page), setOf(row.key)) { model, shown ->
                    scope.launch { model.load(shown) }
                }
                val rows = homeRowsWithFolders(homeRowsWithHub(board.catalogs, null), layout, folder.takeIf { expanded.value })
                Column {
                    HomeFolderButton(rows.first() as HomeRowItem.FolderRow, false, expanded.value, false,
                        Modifier.testTag("fixture-folder")) { expanded.value = !expanded.value }
                    for (item in rows.filterIsInstance<HomeRowItem.CatalogRow>()) {
                        board.Load(item.catalog)
                        PosterRail(item.catalog, onItem = {}, onSeeAll = { grid.value = true })
                    }
                }
                if (grid.value) HomeGenreGrid(board, catalog, { grid.value = false }) {}
            }
        }
        compose.runOnIdle { assertEquals(0, requests) }
        compose.onNodeWithTag("fixture-folder").performClick()
        compose.onNodeWithText("Popular • None").assertExists()
        compose.runOnIdle { assertEquals(1, requests) }
        compose.onNodeWithText("See all").performClick()
        compose.onNodeWithTag("home-genre-grid-more").performScrollTo().performClick()
        compose.runOnIdle {
            assertEquals(2, requests)
            assertEquals(listOf(film), page.state.value.items)
        }
        compose.onNodeWithTag("home-genre-grid-more").assertDoesNotExist()
    }

    @Test fun selectAndClearLiteralNoneInsideFolder() {
        val option = HomeLayout.genreKey(row.localId, "demo", "None")
        val folder = HomeLayout.folderKey("matinee")
        saved.value = saved.value.group(folder, "Matinee", listOf(row.localId)).togglePin(folder)
        editor(false, row.copy(genres = mapOf(option to "None")))
        val key = "layout-row-${row.localId}"
        compose.onNodeWithTag("layout-list").performScrollToNode(hasTestTag(key))
        compose.onNodeWithTag(key).performClick()
        compose.onNodeWithTag("layout-genre").performScrollTo().performClick()
        compose.onNodeWithTag("layout-genre-option-0").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(option, saved.value.genres[row.localId]) }
        compose.onNodeWithTag(key).performClick()
        compose.onNodeWithTag("layout-genre").performScrollTo().performClick()
        compose.onNodeWithTag("layout-genre-clear").performScrollTo().performClick()
        compose.runOnIdle {
            assertTrue(saved.value.genres.isEmpty())
            assertTrue(folder in saved.value.pinned)
            assertEquals(listOf(row.localId), saved.value.folders.single().members)
        }
    }

    @Test fun removedCatalogueCanBeClearedWithoutResettingFoldersOrOtherFilters() {
        val missing = HomeLayout.rowKey("previous|movie|missing")
        val option = HomeLayout.genreKey(row.localId, "demo", "None")
        val folder = HomeLayout.folderKey("matinee")
        saved.value = saved.value.group(folder, "Matinee", listOf(row.localId, missing))
            .selectGenre(missing, HomeLayout.genreKey(missing, "previous", "Drama"))
            .selectGenre(row.localId, option)
        editor(false, row.copy(genres = mapOf(option to "None")))
        compose.onNodeWithTag("layout-genre-missing").performScrollTo().performClick()
        compose.runOnIdle {
            assertEquals(mapOf(row.localId to option), saved.value.genres)
            assertEquals(listOf(row.localId, missing), saved.value.folders.single().members)
        }
    }

    @Test fun phoneCreateRenameRemovePreservesCatalogue() {
        editor(false)
        val catalog = "layout-row-${row.localId}"
        compose.onNodeWithTag("layout-list").performScrollToNode(hasTestTag(catalog))
        compose.onNodeWithTag(catalog).performClick()
        compose.onNodeWithTag("layout-new").performScrollTo().performClick()
        compose.onNodeWithTag("layout-name").performTextReplacement("Matinee")
        compose.onNodeWithTag("layout-save").performClick()
        val folder = compose.runOnIdle { saved.value.folders.single() }
        assertEquals(listOf(row.localId), folder.members)
        compose.onNodeWithTag("layout-row-${folder.id}").performScrollTo().performClick()
        compose.onNodeWithTag("layout-rename").performScrollTo().performClick()
        compose.onNodeWithTag("layout-name").performTextReplacement("Weekend")
        compose.onNodeWithTag("layout-save").performClick()
        compose.runOnIdle { assertEquals("Weekend", saved.value.folders.single().name) }
        compose.onNodeWithTag("layout-row-${folder.id}").performScrollTo().performClick()
        compose.onNodeWithTag("layout-remove").performScrollTo().performClick()
        compose.runOnIdle { assertTrue(saved.value.folders.isEmpty()) }
        compose.onNodeWithTag(catalog).assertExists()
    }

    @Test fun searchRequiresAnExplicitCatalogueAndOpensTheOriginalResult() {
        var chosen: MetaItem? = null
        val film = MetaItem("tt1", MediaType.MOVIE, "Matinee")
        val requests = mutableListOf<Pair<String, String?>>()
        compose.setContent {
            VortXTheme {
                BingeCatBrowser(false, true, listOf(row), onBack = {}, onItem = { chosen = it }) { id, query ->
                    requests += id to query
                    Result.success(HomeCataloguePage(listOf(film), { true }, null))
                }
            }
        }
        compose.onNodeWithTag("bingecat-query").performTextReplacement("Matinee")
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
        compose.onNodeWithTag("bingecat-source-${row.localId}").performClick()
        compose.waitForIdle()
        compose.runOnIdle { assertEquals(listOf(row.localId to "Matinee"), requests) }
        compose.onNodeWithTag("bingecat-item-0").performClick()
        compose.runOnIdle { assertSame(film, chosen) }
    }

    private fun enter(tag: String, pinned: Boolean = false) {
        compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
        val node = compose.onNodeWithTag(tag)
        if (!pinned) node.performScrollTo()
        node.assertIsDisplayed().performSemanticsAction(SemanticsActions.RequestFocus)
        compose.waitForIdle()
        compose.onNodeWithTag(tag).assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
    }

    @Test fun tvRemoteAppliesGenreAndRestoresRowFocus() {
        val option = HomeLayout.genreKey(row.localId, "demo", "Drama")
        editor(true, row.copy(genres = mapOf(option to "Drama")))
        compose.onNodeWithTag("layout-list").performScrollToNode(hasTestTag("layout-row-${row.localId}"))
        enter("layout-row-${row.localId}")
        enter("layout-genre")
        enter("layout-genre-option-0")
        compose.runOnIdle { assertEquals(option, saved.value.genres[row.localId]) }
        compose.onNodeWithTag("layout-row-${row.localId}").assertIsFocused()
    }

    @Test fun tvRemoteGroupsAndRestoresFocusToTheEditedFolder() {
        editor(true)
        enter("layout-bingecat")
        enter("layout-row-${HomeLayout.bingeCat}")
        enter("layout-pin")
        compose.runOnIdle { assertTrue(HomeLayout.bingeCat in saved.value.pinned) }
        compose.onNodeWithTag("layout-row-${HomeLayout.bingeCat}").assertIsFocused()
    }

    @Test fun narrowTouchRowPreviewCanBeCancelledAppliedAndResetInsideAFolder() {
        val folder = HomeLayout.folderKey("weekend")
        saved.value = HomeLayout().group(folder, "Weekend", listOf(row.localId))
        compose.setContent {
            VortXTheme {
                Column(Modifier.width(300.dp)) {
                    HomeLayoutEditor(false, saved.value, listOf(row), false, 0, onSave = { saved.value = it; true },
                        onAddons = null, onImport = null, onClose = {})
                }
            }
        }
        val target = "layout-row-${row.localId}"
        fun tap(tag: String) { compose.onNodeWithTag(tag).performScrollTo().performClick() }
        tap("layout-hide-repeats")
        compose.onNodeWithTag("layout-list").performScrollToNode(hasTestTag(target))
        tap(target)
        tap("layout-style")
        tap("layout-style-latest")
        tap("layout-style-landscape")
        compose.onNodeWithTag("layout-style-preview").assertExists()
        compose.runOnIdle { assertTrue(saved.value.rowStyles.isEmpty()) }
        compose.onNodeWithTag("layout-style-cancel").assertIsDisplayed().performClick()
        compose.runOnIdle { assertTrue(saved.value.rowStyles.isEmpty()) }
        tap("layout-style")
        tap("layout-style-earliest")
        tap("layout-style-portrait")
        compose.onNodeWithTag("layout-style-save").assertIsDisplayed().performClick()
        compose.runOnIdle {
            assertEquals(HomeRowStyle(HomeRank.EARLIEST, false), saved.value.rowStyles[row.localId])
            assertFalse(saved.value.hideRepeats)
        }
        tap(target)
        tap("layout-style")
        tap("layout-style-defaults")
        compose.onNodeWithTag("layout-style-save").assertIsDisplayed().performClick()
        compose.runOnIdle {
            assertTrue(saved.value.rowStyles.isEmpty())
            assertFalse(saved.value.hideRepeats)
            assertEquals(folder, saved.value.folders.single().id)
        }
    }

    @Test fun tvRemoteKeepsRepeatFocusAndReturnsToTheSameCatalogueAfterAStyleEdit() {
        editor(true)
        enter("layout-hide-repeats")
        compose.onNodeWithTag("layout-hide-repeats").assertIsFocused()
        val target = "layout-row-${row.localId}"
        compose.onNodeWithTag("layout-list").performScrollToNode(hasTestTag(target))
        enter(target)
        enter("layout-style")
        enter("layout-style-latest")
        enter("layout-style-landscape")
        enter("layout-style-save", pinned = true)
        compose.onNodeWithTag(target).assertIsFocused()
        compose.runOnIdle {
            assertFalse(saved.value.hideRepeats)
            assertEquals(HomeRowStyle(HomeRank.LATEST, true), saved.value.rowStyles[row.localId])
        }
    }
}
