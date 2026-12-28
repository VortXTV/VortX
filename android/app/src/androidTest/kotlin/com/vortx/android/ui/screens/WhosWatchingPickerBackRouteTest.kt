package com.vortx.android.ui.screens

import android.view.KeyEvent
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.Density
import com.vortx.android.profile.UserProfile
import com.vortx.android.ui.profilepicker.ProfilePickerAvatar
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Actual Compose coverage for the phone launch picker's state-aware system Back policy. */
@RunWith(AndroidJUnit4::class)
class WhosWatchingPickerBackRouteTest {
    @get:Rule val compose = createComposeRule()

    private fun show(pinInitially: Boolean = false, editorInitially: Boolean = false) {
        compose.setContent {
            VortXTheme {
                PhoneBackHarness(pinInitially = pinInitially, editorInitially = editorInitially)
            }
        }
        compose.waitForIdle()
    }

    @Test
    fun activeAndLockedBadgesStayInTheCornerAtPhoneAndTvSizes() {
        val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "M", isOwner = true)
        val locked = owner.copy(pin = UserProfile.pinHash("1234", owner.id))
        var side by mutableStateOf(44.dp)
        var profile by mutableStateOf(owner)
        compose.setContent {
            VortXTheme {
                val scale = if (side == 44.dp) 2f else 1f
                CompositionLocalProvider(LocalDensity provides Density(LocalDensity.current.density, scale)) {
                    Box(Modifier.size(side).testTag("avatar")) {
                        ProfilePickerAvatar(profile, true, side, RoundedCornerShape(12.dp), isTv = side == 120.dp)
                    }
                }
            }
        }
        for (size in listOf(44.dp, 88.dp, 120.dp, 160.dp)) {
            for (candidate in listOf(owner, locked)) {
                compose.runOnIdle {
                    side = size
                    profile = candidate
                }
                val outer = compose.onNodeWithTag("avatar").fetchSemanticsNode().boundsInRoot
                val label = if (candidate.hasPin) "Locked" else "Active profile"
                val badge = compose.onNodeWithContentDescription(label).assertIsDisplayed()
                    .fetchSemanticsNode().boundsInRoot
                assertTrue(outer.contains(badge.center))
                assertTrue(badge.top >= outer.center.y)
                assertTrue(badge.left >= outer.center.x || badge.right <= outer.center.x)
                val glyph = compose.onNodeWithText("M").fetchSemanticsNode().boundsInRoot
                val nearest = androidx.compose.ui.geometry.Offset(
                    badge.center.x.coerceIn(glyph.left, glyph.right),
                    badge.center.y.coerceIn(glyph.top, glyph.bottom),
                )
                assertTrue((badge.center - nearest).getDistance() >= badge.width / 2f)
                compose.onNodeWithContentDescription(if (candidate.hasPin) "Active profile" else "Locked")
                    .assertDoesNotExist()
            }
        }
    }

    @Test
    fun compactGateScrollsToActionsWithoutBypassingThePin() {
        val profile = UserProfile(
            id = UserProfile.OWNER_ID, name = "Main", avatar = "M", isOwner = true,
            pin = UserProfile.pinHash("1234", UserProfile.OWNER_ID),
        )
        var unlocks = 0
        compose.setContent {
            VortXTheme {
                Box(Modifier.size(280.dp, 180.dp)) {
                    PinGate(profile, onUnlock = { unlocks++ }, onCancel = {})
                }
            }
        }
        compose.onNodeWithText("Unlock").assertIsNotEnabled()
        compose.onNode(hasSetTextAction()).performScrollTo().performTextReplacement("0000")
        compose.onNodeWithText("Unlock").performScrollTo().performClick()
        compose.onNodeWithText("Wrong PIN", useUnmergedTree = true).performScrollTo().assertIsDisplayed()
        compose.runOnIdle { assertEquals(0, unlocks) }
        compose.onNode(hasSetTextAction()).performScrollTo().performTextReplacement("1234")
        compose.onNodeWithText("Unlock").performScrollTo().performClick()
        compose.runOnIdle { assertEquals(1, unlocks) }
    }

    private fun back() {
        InstrumentationRegistry.getInstrumentation()
            .sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
        compose.waitForIdle()
    }

    @Test
    fun backCancelsPinBeforeFinishingPicker() {
        show(pinInitially = true)

        back()

        compose.onNodeWithTag("phone-back-pin").assertTextEquals("hidden")
        compose.onNodeWithTag("phone-back-editor").assertTextEquals("hidden")
        compose.onNodeWithTag("phone-back-done").assertTextEquals("waiting")
    }

    @Test
    fun backCancelsEditorWithoutSubmittingOrFinishingPicker() {
        show(editorInitially = true)

        back()

        compose.onNodeWithTag("phone-back-pin").assertTextEquals("hidden")
        compose.onNodeWithTag("phone-back-editor").assertTextEquals("hidden")
        compose.onNodeWithTag("phone-back-done").assertTextEquals("waiting")
    }

    @Test
    fun pinPrecedenceWinsWhenPinAndEditorStatesOverlap() {
        show(pinInitially = true, editorInitially = true)

        back()

        compose.onNodeWithTag("phone-back-pin").assertTextEquals("hidden")
        compose.onNodeWithTag("phone-back-editor").assertTextEquals("visible")
        compose.onNodeWithTag("phone-back-done").assertTextEquals("waiting")
    }

    @Test
    fun backFinishesPickerOnlyWhenNoTransientStateIsActive() {
        show()

        back()

        compose.onNodeWithTag("phone-back-pin").assertTextEquals("hidden")
        compose.onNodeWithTag("phone-back-editor").assertTextEquals("hidden")
        compose.onNodeWithTag("phone-back-done").assertTextEquals("done")
    }

    @Composable
    private fun PhoneBackHarness(pinInitially: Boolean, editorInitially: Boolean) {
        var pinVisible by remember { mutableStateOf(pinInitially) }
        var editorVisible by remember { mutableStateOf(editorInitially) }
        var done by remember { mutableStateOf(false) }
        WhosWatchingBackHandler(
            pinVisible = pinVisible,
            editorVisible = editorVisible,
            onCancelPin = { pinVisible = false },
            onCancelEditor = { editorVisible = false },
            onDone = { done = true },
        )
        Column(Modifier.fillMaxSize()) {
            Text(if (pinVisible) "visible" else "hidden", Modifier.testTag("phone-back-pin"))
            Text(if (editorVisible) "visible" else "hidden", Modifier.testTag("phone-back-editor"))
            Text(if (done) "done" else "waiting", Modifier.testTag("phone-back-done"))
        }
    }
}
