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
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.pressKey
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.home.CatalogLayoutEditor
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeWatchOptions
import com.vortx.android.ui.components.HomeLayoutEditor
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class HomeReleaseDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val row = CatalogLayoutEditor.Entry("source|movie|new", "New", "movie", "Cinema", false)
    private val saved = mutableStateOf(HomeLayout(watch = HomeWatchOptions(recent = true)))
    private lateinit var input: InputModeManager
    private val target = "layout-row-${row.localId}"

    private fun editor(tv: Boolean) {
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme {
                HomeLayoutEditor(tv, saved.value, listOf(row), false, 0,
                    onSave = { saved.value = it; true }, onAddons = null, onImport = null, onClose = {})
            }
        }
        if (tv) compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNodeWithTag("layout-list").performScrollToNode(hasTestTag(target))
    }

    @Test fun manualSelectionAndAutomaticReleasesLeaveWatchingPreferencesAlone() {
        editor(false)
        compose.onNodeWithTag(target).performClick()
        compose.onNodeWithTag("layout-release-source").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(setOf(row.localId), saved.value.releaseSources) }
        compose.onNodeWithTag("layout-list").performScrollToNode(hasTestTag("layout-release-clear"))
        compose.onNodeWithTag("layout-release-clear").performScrollTo().performClick()
        compose.runOnIdle {
            assertTrue(saved.value.releaseSources.isEmpty())
            assertFalse(saved.value.releasesEnabled)
            assertTrue(saved.value.watch.recent)
        }
        compose.onNodeWithTag("layout-release-auto").performScrollTo().performClick()
        compose.runOnIdle { assertTrue(saved.value.automaticReleases && saved.value.watch.recent) }
    }

    @Test fun tvRemoteReturnsToSourceAfterSelection() {
        editor(true)
        fun activate(tag: String) {
            val action = compose.onNodeWithTag(tag)
            action.performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
            compose.waitForIdle()
            action.assertIsFocused().performKeyInput { pressKey(Key.Enter) }
            compose.waitForIdle()
        }
        activate(target)
        activate("layout-release-source")
        compose.runOnIdle { assertEquals(setOf(row.localId), saved.value.releaseSources) }
        compose.onNodeWithTag(target).assertIsFocused()
    }
}
