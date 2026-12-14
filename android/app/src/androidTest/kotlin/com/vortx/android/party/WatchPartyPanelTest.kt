package com.vortx.android.party

import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertHasClickAction
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.theme.VortXTheme
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextReplacement
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.sync.WatchPartyAuthSnapshot
import kotlinx.coroutines.awaitCancellation
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Real panel and session. Transport only records attempted requests and can never leave this process. */
@RunWith(AndroidJUnit4::class)
class WatchPartyPanelTest {
    @get:Rule val compose = createComposeRule()
    private var available = true
    private var checks = 0
    private var television = false
    private val requests = mutableListOf<String>()
    private val room = "R".repeat(24)
    private val link = WatchPartyInvite.make(room, "I".repeat(24), ByteArray(32)).let {
        try { it.link() } finally { it.erase() }
    }
    private val owner = WatchPartyOwnerStamp("session", 1, 1, "T".repeat(43),
        "12345678-1234-1234-1234-123456789abc", "profile", 1)
    private val token = PlaybackOwnerToken()
    private val session = WatchPartyClientSession(
        authAuthority = object : WatchPartyAuthAuthority {
            override fun capture() = WatchPartyAuthSnapshot.capture("synthetic", owner.accountId, owner.profileId,
                1, 1, owner.ownerEpoch, token)
            override fun isCurrent(snapshot: WatchPartyAuthSnapshot) = capture()?.let(snapshot::sameAuthorityAs) == true
        },
        currentOwner = { owner },
        chatAccess = { WatchPartyChat.Access(if (television) WatchPartyChat.Device.TV else WatchPartyChat.Device.PHONE, token) },
        apply = { _, _, _ -> error("No controls before connection") },
        transport = object : WatchPartyServiceTransport {
            override suspend fun available(): Boolean { checks++; return available }
            override suspend fun post(path: String, bearer: String, body: JSONObject): JSONObject {
                requests += path
                awaitCancellation()
            }
            override fun open(roomId: String, ticket: String): WatchPartySocket = error("No socket expected")
        },
    )

    @After fun close() { compose.runOnIdle { session.close() } }

    @Test fun homeRowReservesANamedTargetAndKeepsTheRoomWhenTheWidthChanges() {
        var width by mutableStateOf(274.dp)
        var scale by mutableStateOf(1f)
        lateinit var room: WatchPartyRoom
        compose.setContent {
            val scope = rememberCoroutineScope()
            room = remember { WatchPartyRoom(session, WatchPartySearch(scope) { _, _ -> emptyMap() }) { true } }
            CompositionLocalProvider(LocalDensity provides Density(1f, scale)) {
                VortXTheme(useProfileTheme = false) {
                    WatchPartyPhoneHomeRow(room, Modifier.width(width)) {
                        Chip("Featured", true, {}, Modifier.heightIn(min = 48.dp))
                        Chip("Discover", false, {}, Modifier.heightIn(min = 48.dp))
                    }
                }
            }
        }
        val icon = compose.onNodeWithContentDescription("Watch Party")
        val action = icon.assertIsDisplayed().assertHasClickAction().fetchSemanticsNode().boundsInRoot
        val discover = compose.onNodeWithText("Discover").fetchSemanticsNode().boundsInRoot
        assertTrue(action.width >= 48 && action.height >= 48)
        assertTrue(action.left >= discover.right && action.center.y in discover.top..discover.bottom)
        compose.onNodeWithText("Watch Party").assertDoesNotExist()
        icon.performClick()
        val original = compose.runOnIdle {
            assertTrue(room.showing)
            width = 384.dp
            room
        }
        compose.onNodeWithText("Watch Party").assertIsDisplayed().assertHasClickAction()
        icon.assertDoesNotExist()
        compose.runOnIdle {
            assertTrue(original === room && room.showing)
            scale = 2f
            width = 240.dp
        }
        icon.assertIsDisplayed().assertHasClickAction()
        compose.runOnIdle { assertEquals(0, checks); assertTrue(requests.isEmpty()) }
    }

    @Test fun focusedPartyTextOverridesTheThemeForContrast() {
        compose.setContent { VortXTheme(useProfileTheme = false) { WatchPartyButton(session) {} } }
        val button = compose.onNodeWithText("Watch Party")
        button.performSemanticsAction(SemanticsActions.RequestFocus).assertIsFocused()
        val layouts = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText("Watch Party", useUnmergedTree = true)
            .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(Color.Black, layouts.single().layoutInput.style.color)
        compose.runOnIdle { assertEquals(0, checks); assertTrue(requests.isEmpty()) }
    }

    private fun review() {
        var visible by mutableStateOf(true)
        compose.setContent {
            if (visible) WatchPartyPanel(session, "Example show · S2 E3") { visible = false }
        }
        compose.onNodeWithText("Watch Party").assertExists()
        compose.onNodeWithText("Start a party").assertExists()
        compose.onNodeWithText("Join a party").performScrollTo().performClick()
        compose.onNodeWithText("Paste invite").assertExists()
        val field = compose.onNode(hasSetTextAction())
        field.performTextReplacement(link)
        field.performTextReplacement("x".repeat(1025))
        compose.onNodeWithText("Review invite").assertIsNotEnabled()
        field.performTextReplacement(link)
        compose.onNodeWithText("Review invite").performScrollTo().performClick()
        compose.onNodeWithText("Playing on this device").assertExists()
        compose.onNodeWithText("Example show · S2 E3").assertExists()
        compose.onNodeWithText(room, substring = true).assertDoesNotExist()
        compose.onNodeWithText("Decline").assertIsFocused()
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
    }

    @Test fun showingTheLabelledPlayerButtonDoesNotContactTheService() {
        var visible by mutableStateOf(false)
        compose.setContent {
            WatchPartyButton(session) { visible = true }
            if (visible) WatchPartyPanel(session, "Example") { visible = false }
        }
        compose.onNodeWithText("Watch Party").assertExists()
        compose.runOnIdle { assertEquals(0, checks); assertTrue(requests.isEmpty()) }
        compose.onNodeWithText("Watch Party").performClick()
        compose.onNodeWithText("Join a party").performScrollTo().performClick()
        compose.onNodeWithText("Pair by phone").assertDoesNotExist()
        compose.runOnIdle { assertEquals(1, checks); assertTrue(requests.isEmpty()) }
    }

    @Test fun tvMustExplicitlyChoosePairingAndCanCancelBeforeACodeReturns() {
        television = true
        compose.setContent { WatchPartyPanel(session, "Example") {} }
        compose.onNodeWithText("Join a party").performScrollTo().performClick()
        compose.onNodeWithText("Pair by phone").assertIsFocused()
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
        compose.onNodeWithText("Pair by phone").performScrollTo().performClick()
        compose.onNodeWithText("Cancel pairing").performClick()
        compose.onNodeWithText("Pair by phone").assertExists()
        compose.runOnIdle { assertEquals(listOf("/handoff"), requests) }
    }

    @Test fun serviceOffWithholdsRoomActionsAndOffersRetry() {
        available = false
        compose.setContent { WatchPartyPanel(session, "Example show · S2 E3") {} }
        compose.onNodeWithText("Start a party").assertDoesNotExist()
        compose.onNodeWithText("Join a party").assertDoesNotExist()
        compose.runOnIdle { assertEquals(1, checks); available = true }
        compose.onNodeWithText("Try again").performClick()
        compose.onNodeWithText("Start a party").assertExists()
        compose.onNodeWithText("Join a party").assertExists()
        compose.runOnIdle { assertEquals(2, checks); assertTrue(requests.isEmpty()) }
    }

    @Test fun cancelDismissesWithoutJoining() {
        review()
        compose.onNodeWithText("Decline").performClick()
        compose.onNodeWithText("Join party").assertDoesNotExist()
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
    }

    @Test fun confirmIsTheFirstAuthenticatedRequest() {
        review()
        compose.onNodeWithText("Join party").performClick()
        compose.runOnIdle { assertEquals(2, checks); assertEquals(listOf("/$room/join"), requests) }
    }
}
