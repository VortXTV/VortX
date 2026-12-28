package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.R
import com.vortx.android.pairing.AddonPairingProtocol
import com.vortx.android.ui.theme.LocalReducedMotion
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.viewmodel.AddonPairingViewModel.UiState
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class AddonDisplayDeviceTest {
    @get:Rule val compose = createComposeRule()

    private val fragment = "x".repeat(24)
    private val page = AddonPairingProtocol.RELAY_BASE_URL + "/p#" + fragment
    private var state by mutableStateOf<UiState>(UiState.Active(page, emptyList()))
    private var opened: String? = null
    private lateinit var button: String
    private lateinit var unavailable: String
    private lateinit var invalid: String
    private lateinit var qr: String

    private fun mount(tv: Boolean) {
        compose.setContent {
            VortXTheme(oled = tv, useProfileTheme = false) {
                CompositionLocalProvider(
                    LocalLayoutDirection provides LayoutDirection.Rtl,
                    LocalReducedMotion provides true,
                    LocalDensity provides Density(LocalDensity.current.density, 1.8f),
                ) {
                    button = stringResource(R.string.addon_open_pairing)
                    unavailable = stringResource(R.string.addon_browser_failed)
                    invalid = stringResource(R.string.addon_pairing_invalid)
                    qr = stringResource(R.string.addon_pairing_qr)
                    AddonPairingContent(
                        state, onRetry = {}, modifier = Modifier.width(if (tv) 900.dp else 300.dp).fillMaxHeight(),
                        tv = tv, onOpenPage = { opened = it; false },
                    )
                }
            }
        }
        compose.waitForIdle()
    }

    private fun scrollTo(label: String) {
        compose.onNode(hasScrollToIndexAction()).performScrollToNode(hasText(label))
        compose.onNodeWithText(label).assertIsDisplayed()
    }

    @Test fun narrowTouchPairingNeverPrintsTheSessionAndReportsNoBrowser() {
        mount(tv = false)
        compose.onNodeWithContentDescription(qr).assertIsDisplayed()
        compose.onNodeWithText(fragment, substring = true, useUnmergedTree = true).assertDoesNotExist()
        compose.onNodeWithContentDescription(fragment, substring = true, useUnmergedTree = true).assertDoesNotExist()
        scrollTo(button)
        compose.runOnIdle { assertNull(opened) }
        compose.onNodeWithText(button).assertHasClickAction().performClick()
        compose.runOnIdle { assertEquals(page, opened) }
        scrollTo(unavailable)
    }

    @Test fun tvRemoteRequiresAPressAndRetiresTheActionWhenPairingEnds() {
        mount(tv = true)
        scrollTo(button)
        val action = compose.onNodeWithText(button)
        action.performSemanticsAction(SemanticsActions.RequestFocus)
        compose.runOnIdle { assertNull(opened) }
        action.performKeyInput { pressKey(Key.DirectionCenter) }
        compose.runOnIdle { assertEquals(page, opened) }
        scrollTo(unavailable)
        compose.runOnIdle { state = UiState.Ended(emptyList()) }
        compose.onNodeWithText(button).assertDoesNotExist()
        compose.onNodeWithContentDescription(qr).assertDoesNotExist()
    }

    @Test fun invalidSessionHasNeitherQrNorBrowserAction() {
        state = UiState.Active("https://example.invalid/p#$fragment", emptyList())
        mount(tv = false)
        compose.onNodeWithText(invalid).assertIsDisplayed()
        compose.onNodeWithContentDescription(qr).assertDoesNotExist()
        compose.onNodeWithText(button).assertDoesNotExist()
        compose.runOnIdle { assertNull(opened) }
    }
}
