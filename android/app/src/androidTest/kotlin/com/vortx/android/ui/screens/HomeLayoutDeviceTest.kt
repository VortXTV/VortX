package com.vortx.android.ui.screens

import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.HomeLayout
import com.vortx.android.engine.BingeCatPage
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.components.BingeCatBrowser
import com.vortx.android.ui.components.HomeLayoutEditor
import com.vortx.android.ui.theme.VortXTheme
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

    private fun editor(tv: Boolean) {
        compose.setContent {
            inputMode = LocalInputModeManager.current
            VortXTheme {
                HomeLayoutEditor(tv, saved.value, listOf(row), true, 1, onSave = { saved.value = it; true },
                    onAddons = {}, onImport = {}, onClose = {})
            }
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
                    Result.success(BingeCatPage(listOf(film), { true }, null))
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

    @Test fun tvRemoteGroupsAndRestoresFocusToTheEditedFolder() {
        editor(true)
        fun enter(tag: String) {
            compose.runOnIdle { assertTrue(inputMode.requestInputMode(InputMode.Keyboard)) }
            compose.onNodeWithTag(tag).performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
            compose.waitForIdle()
            compose.onNodeWithTag(tag).assertIsFocused().performKeyInput { pressKey(Key.Enter) }
            compose.waitForIdle()
        }
        enter("layout-bingecat")
        enter("layout-row-${HomeLayout.bingeCat}")
        enter("layout-pin")
        compose.runOnIdle { assertTrue(HomeLayout.bingeCat in saved.value.pinned) }
        compose.onNodeWithTag("layout-row-${HomeLayout.bingeCat}").assertIsFocused()
    }
}
