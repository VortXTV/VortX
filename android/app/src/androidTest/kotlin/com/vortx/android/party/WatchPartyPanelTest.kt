package com.vortx.android.party

import androidx.compose.runtime.getValue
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
        apply = { _, _, _ -> error("No controls before connection") },
        transport = object : WatchPartyServiceTransport {
            override suspend fun post(path: String, bearer: String, body: JSONObject): JSONObject {
                requests += path
                awaitCancellation()
            }
            override fun open(roomId: String, ticket: String): WatchPartySocket = error("No socket expected")
        },
    )

    @After fun close() { compose.runOnIdle { session.close() } }

    private fun review() {
        var visible by mutableStateOf(true)
        compose.setContent {
            if (visible) WatchPartyPanel(session, "Example show · S2 E3") { visible = false }
        }
        val field = compose.onNode(hasSetTextAction())
        field.performTextReplacement(link)
        field.performTextReplacement("x".repeat(1025))
        compose.onNodeWithText("Review invite").assertIsNotEnabled()
        field.performTextReplacement(link)
        compose.onNodeWithText("Review invite").performScrollTo().performClick()
        compose.onNodeWithText("Playing on this device").assertExists()
        compose.onNodeWithText("Example show · S2 E3").assertExists()
        compose.onNodeWithText(room, substring = true).assertDoesNotExist()
        compose.onNodeWithText("Cancel").assertIsFocused()
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
    }

    @Test fun cancelDismissesWithoutJoining() {
        review()
        compose.onNodeWithText("Cancel").performClick()
        compose.onNodeWithText("Join party").assertDoesNotExist()
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
    }

    @Test fun confirmIsTheFirstRequest() {
        review()
        compose.onNodeWithText("Join party").performClick()
        compose.runOnIdle { assertEquals(listOf("/$room/join"), requests) }
    }
}
