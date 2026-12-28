package com.vortx.android.ui.settings

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvDestination
import com.vortx.android.ui.tv.TvNavRail
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class ViewerLayoutDeviceTest {
    @get:Rule val compose = createComposeRule()
    private val context = InstrumentationRegistry.getInstrumentation().targetContext
    private var saved: String? = null
    private val viewer = ViewerLayoutState(ViewerLayoutSession({ true }, { saved }, { saved = it }))
    private lateinit var input: InputModeManager
    private var searching by mutableStateOf(false)

    private fun action(id: Int) = compose.onNodeWithText(context.getString(id))

    private fun menu(tv: Boolean) {
        val order = SettingsOrderState(tv, null)
        order.save(SettingsOrder.Default.hide(SettingsSlot.PLAYBACK).pin(SettingsSlot.SOURCES))
        val menu = SettingsMenu<String>().apply {
            section(SettingsSlot.PROFILES, "Profiles", matches = false, body = "Profiles")
            section(SettingsSlot.PLAYBACK, "Playback", body = "Hidden")
            section(SettingsSlot.SOURCES, "Sources", matches = false, body = "Pinned")
            section(SettingsSlot.SERVERS, "Servers", matches = false, body = "Servers")
        }
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                input = LocalInputModeManager.current
                CompositionLocalProvider(LocalViewerLayout provides viewer) {
                    Column(Modifier.verticalScroll(rememberScrollState())) {
                        SettingsOrderControls(order, menu, searching, clearSearch = { searching = false }) { label, _, focus, open ->
                            Button(open, modifier = Modifier.focusRequester(focus)) { Text(label) }
                        }
                        menu.visible(order.layout, viewer.expanded, searching, viewer.value.simple).forEach { Text(it.body) }
                    }
                }
            }
        }
        if (tv) compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
    }

    @Test fun previewCancelAndApplyPreservePinsAndRestoreThePreviousLayoutOnExit() {
        menu(tv = false)
        action(R.string.simple_view).performClick()
        action(R.string.simple_view_preview).assertExists()
        action(R.string.settings_order_cancel).performClick()
        compose.runOnIdle { assertNull(saved) }
        action(R.string.simple_view).performClick()
        action(R.string.settings_order_apply).performClick()
        compose.onNodeWithText("Pinned").assertExists()
        compose.onNodeWithText("Hidden").assertDoesNotExist()
        compose.onNodeWithText("Servers").assertDoesNotExist()
        action(R.string.simple_view_all).performClick()
        compose.onNodeWithText("Hidden").assertExists()
        compose.onNodeWithText("Servers").assertExists()
        action(R.string.simple_view_less).performClick()
        compose.onNodeWithText("Servers").assertDoesNotExist()
        action(R.string.simple_view_off).performClick()
        compose.onNodeWithText("Servers").assertExists()
        compose.onNodeWithText("Hidden").assertDoesNotExist()
        compose.runOnIdle { assertNull(saved) }
    }

    @Test fun tvEscapeAndApplyReturnFocusAndAllSettingsClearsActiveSearch() {
        menu(tv = true)
        action(R.string.simple_view).requestFocus().performKeyInput { pressKey(Key.DirectionCenter) }
        compose.onNode(isDialog()).performKeyInput { pressKey(Key.Escape) }
        action(R.string.simple_view).assertIsFocused().performKeyInput { pressKey(Key.Enter) }
        action(R.string.settings_order_apply).requestFocus().performKeyInput { pressKey(Key.DirectionCenter) }
        action(R.string.simple_view_all).assertIsFocused()
        compose.runOnIdle { searching = true }
        compose.onNodeWithText("Hidden").assertExists()
        compose.onNodeWithText("Profiles").assertDoesNotExist()
        action(R.string.simple_view_all).performClick()
        compose.onNodeWithText("Profiles").assertExists()
        compose.onNodeWithText("Hidden").assertExists()
        action(R.string.simple_view_off).requestFocus().performKeyInput { pressKey(Key.Enter) }
        action(R.string.simple_view).assertIsFocused()
        compose.runOnIdle { assertFalse(searching); assertNull(saved) }
    }

    @Test fun remoteCanReadTheEntirePreviewAtLargeTextOnShortDisplays() {
        var mounted by mutableStateOf(false)
        compose.setContent {
            input = LocalInputModeManager.current
            VortXTheme(useProfileTheme = false) {
                CompositionLocalProvider(LocalDensity provides Density(1f, 1.6f)) {
                    Box(Modifier.size(360.dp, 320.dp)) {
                        if (mounted) SimpleViewPreviewContent(4, 16, true, {}, {})
                        else Button({ mounted = true }) { Text("Open preview") }
                    }
                }
            }
        }
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        compose.onNodeWithText("Open preview").requestFocus().performKeyInput { pressKey(Key.DirectionCenter) }
        val footer = action(R.string.settings_order_local)
        footer.assertIsNotDisplayed()
        var sawImpact = false
        repeat(20) {
            if (action(R.string.simple_view_preview).isDisplayed()) sawImpact = true
            if (!footer.isDisplayed()) compose.onNode(isFocused()).performKeyInput { pressKey(Key.DirectionDown) }
        }
        assertTrue(sawImpact)
        footer.assertIsDisplayed()
        action(R.string.settings_order_apply).assertIsDisplayed()
        action(R.string.settings_order_cancel).assertIsDisplayed()
    }

    @Test fun tvTopBarRevealsHomeOnBackWithoutAddingHiddenTabs() {
        var selected by mutableStateOf(TvDestination.SETTINGS)
        val destinations = TvDestination.entries.filterNot { it == TvDestination.LIVE }
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                CompositionLocalProvider(LocalDensity provides Density(1f, 1.2f)) {
                    Box(Modifier.width(450.dp)) {
                        TvNavRail(destinations, selected, null, top = true) { selected = it }
                    }
                }
            }
        }
        compose.onNodeWithText("Settings").assertIsDisplayed().assertIsSelected()
        compose.runOnIdle { selected = TvDestination.HOME }
        compose.onNodeWithText("Home").assertIsDisplayed().assertIsSelected()
        compose.onNodeWithText("Live TV").assertDoesNotExist()
    }

    @Test fun allSettingsSurvivesAnEditorButClosesWhenTheViewerChangesTabs() {
        assertTrue(viewer.save(viewer.value, ViewerLayout(simple = true)))
        var inSettings by mutableStateOf(true)
        var nested by mutableStateOf(false)
        compose.setContent {
            CompositionLocalProvider(LocalViewerLayout provides viewer) {
                if (!nested) ViewerSettingsVisit(inSettings)
            }
        }
        compose.runOnIdle {
            viewer.expanded = true
            nested = true
        }
        compose.runOnIdle { nested = false }
        compose.runOnIdle {
            assertTrue(viewer.expanded)
            inSettings = false
        }
        compose.runOnIdle {
            assertFalse(viewer.expanded)
            assertTrue(viewer.value.simple)
        }
    }

    @Test fun tvDisplayChoicesPreserveSimpleViewAndTouchNavigation() {
        val original = ViewerLayout(simple = true, navigation = ViewerNavigation.BOTTOM)
        assertTrue(viewer.save(viewer.value, original))
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                CompositionLocalProvider(LocalViewerLayout provides viewer) {
                    input = LocalInputModeManager.current
                    Column(Modifier.verticalScroll(rememberScrollState())) { ViewerLayoutControls(tv = true) }
                }
            }
        }
        compose.runOnIdle { assertTrue(input.requestInputMode(InputMode.Keyboard)) }
        fun choose(id: Int) {
            action(id).performScrollTo().requestFocus().assertIsFocused()
                .performKeyInput { pressKey(Key.DirectionCenter) }
        }
        choose(R.string.viewer_typeface_serif)
        choose(R.string.viewer_background_ocean)
        choose(R.string.viewer_comfortable)
        choose(R.string.viewer_navigation_top)
        choose(R.string.viewer_safe)
        compose.runOnIdle {
            assertEquals(original.copy(typeface = ViewerTypeface.SERIF, background = ViewerBackground.OCEAN,
                comfortable = true, topOnTv = true, extraTvInsets = true), ViewerLayout.decode(saved))
        }
    }
}
