package com.vortx.android.party

import android.os.Build
import android.view.KeyEvent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.player.findActivity
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.graphics.toPixelMap
import androidx.compose.ui.input.InputMode
import androidx.compose.ui.input.InputModeManager
import androidx.compose.ui.platform.LocalInputModeManager
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.WindowInfo
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assertHasClickAction
import androidx.compose.ui.test.captureToImage
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotDisplayed
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.ui.CinemaCompactTopBar
import com.vortx.android.ui.theme.LocalGlassOpaque
import com.vortx.android.ui.theme.LocalVortXColors
import com.vortx.android.ui.theme.VortXGlass
import com.vortx.android.ui.tv.TvDestination
import com.vortx.android.ui.tv.TvHomeQuickActions
import com.vortx.android.ui.tv.TvNavRail
import com.vortx.android.ui.theme.VortXTheme
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasSetTextAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.isFocused
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performTextReplacement
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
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

    private val input = InstrumentationRegistry.getInstrumentation()
    private var remote = false

    // Standard Android buttons reject keyboard focus in touch mode. Select TV surfaces with
    // the same D-pad events a remote sends, without a pointer tap switching the mode back.
    private fun remoteMode() {
        remote = true
        input.setInTouchMode(false)
        input.waitForIdleSync()
    }

    private fun SemanticsNodeInteraction.remoteSelect() {
        assertIsFocused()
        input.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_CENTER)
        compose.waitForIdle()
    }

    @After fun close() {
        try {
            compose.runOnIdle { session.close() }
        } finally {
            if (remote) {
                if (Build.VERSION.SDK_INT >= 33) input.resetInTouchMode() else input.setInTouchMode(true)
            }
        }
    }

    @Test fun tvConnectedRoomKeepsTitleAndControlsVisibleWithSafeFocus() {
        remoteMode()
        var exited = false
        var left = false
        var canvas = Color.Unspecified
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(1f, 1f)) {
                VortXTheme(useProfileTheme = false) {
                    canvas = VortXTheme.colors.canvas
                    Box(Modifier.width(960.dp).height(540.dp).background(Color.White)) {
                        TvPartyRoomContent(
                            role = "You’re the host · 2 joined", back = "Back to video",
                            onBack = { exited = true }, onLeave = { left = true }, onBreak = {},
                            titleContent = { androidx.compose.material3.Text("Current episode") },
                            controls = {
                                androidx.compose.material3.Text("Private invite")
                                androidx.compose.material3.Text("Show invite QR")
                                repeat(30) { androidx.compose.material3.Text("Message") }
                            },
                        )
                    }
                }
            }
        }
        val title = compose.onNodeWithText("Current episode").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val qr = compose.onNodeWithText("Show invite QR").assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        assertTrue(title.right < qr.left)
        compose.onNodeWithText("Take a break").assertIsDisplayed().assertHasClickAction()
        compose.onNodeWithText("Leave party").assertIsDisplayed().assertHasClickAction()
        compose.waitUntil(timeoutMillis = 3_000) {
            compose.onAllNodes(hasText("Back to video") and isFocused()).fetchSemanticsNodes().size == 1
        }
        val back = compose.onNodeWithText("Back to video").assertIsDisplayed().assertIsFocused()
        val bounds = back.fetchSemanticsNode().boundsInRoot
        assertTrue(bounds.height >= 48)
        // A bright frame behind the room must not bleed into the gap beside Back.
        val pixels = compose.onRoot().captureToImage().toPixelMap()
        assertEquals(canvas.toArgb(), pixels[bounds.left.toInt() - 20, bounds.center.y.toInt()].toArgb())
        val layouts = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText("Back to video", useUnmergedTree = true)
            .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(Color.White, layouts.single().layoutInput.style.color)
        back.remoteSelect()
        compose.runOnIdle { assertTrue(exited && !left); assertTrue(requests.isEmpty()) }
    }

    @Test fun tvRoomWaitsForRemoteInputBeforeRequestingBackFocus() {
        remote = true
        var showRoom by mutableStateOf(false)
        lateinit var root: android.view.View
        lateinit var window: WindowInfo
        lateinit var mode: InputModeManager
        fun awaitMode(expected: InputMode) {
            compose.waitUntil(timeoutMillis = 3_000) {
                compose.runOnIdle {
                    root.hasWindowFocus() && window.isWindowFocused &&
                        root.isInTouchMode == (expected == InputMode.Touch) && mode.inputMode == expected
                }
            }
        }
        // Mount the room only after the window and Compose agree on the starting mode.
        // An earlier Keyboard observation could consume the room's one initial focus request.
        compose.setContent {
            root = LocalView.current
            window = LocalWindowInfo.current
            mode = LocalInputModeManager.current
            if (!showRoom) return@setContent
            CompositionLocalProvider(LocalDensity provides Density(1f, 1f)) {
                VortXTheme(useProfileTheme = false, oled = true) {
                    Box(Modifier.width(960.dp).height(540.dp)) {
                        TvPartyRoomContent(
                            role = "Host", back = "Back to video", onBack = {}, onLeave = {},
                            onBreak = {}, titleContent = {}, controls = {},
                        )
                    }
                }
            }
        }
        input.setInTouchMode(true)
        awaitMode(InputMode.Touch)
        compose.runOnIdle { showRoom = true }
        compose.onNodeWithText("Back to video").assertIsDisplayed().assertIsNotFocused()
        awaitMode(InputMode.Touch)
        remoteMode()
        awaitMode(InputMode.Keyboard)
        compose.waitUntil(timeoutMillis = 3_000) {
            compose.onAllNodes(hasText("Back to video") and isFocused()).fetchSemanticsNodes().size == 1
        }
        input.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_LEFT)
        compose.waitForIdle()
        compose.onNodeWithText("Leave party").assertIsFocused()
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun tvRemoteCanReadEveryChatMessageBeforeTheFooter() {
        remoteMode()
        val lines = List(8) { WatchPartyChat.Line("Message ${it + 1}", it == 7, it.toLong()) }
        var exited = false
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(1f, 1f)) {
                VortXTheme(useProfileTheme = false) {
                    Box(Modifier.width(960.dp).height(540.dp)) {
                        TvPartyRoomContent(
                            role = "Following the host · 2 joined", back = "Back to video",
                            onBack = { exited = true }, onLeave = { error("Unexpected leave") }, onBreak = null,
                            titleContent = { androidx.compose.material3.Text("Current episode") },
                            controls = {
                                androidx.compose.material3.Button(onClick = {}) {
                                    androidx.compose.material3.Text("Mute and clear chat")
                                }
                                PartyChatLines(lines)
                            },
                        )
                    }
                }
            }
        }
        compose.onNodeWithText("Member · Message 1").assertIsNotDisplayed()
        var current = compose.onNodeWithText("Mute and clear chat").performSemanticsAction(SemanticsActions.RequestFocus)
        for (index in 8 downTo 1) {
            current.assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
            val text = if (index == 8) "You · Message 8" else "Member · Message $index"
            current = compose.onNodeWithText(text).assertIsFocused().assertIsDisplayed()
        }
        val layouts = mutableListOf<TextLayoutResult>()
        current.performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(Color.White, layouts.single().layoutInput.style.color)
        current.performKeyInput { pressKey(Key.DirectionDown) }
        compose.onNodeWithText("Back to video").assertIsFocused().assertIsDisplayed()
        compose.runOnIdle { assertTrue(!exited && requests.isEmpty()) }
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun sidebarRemoteReadsEveryLineHidesAndReturnsWithoutMuting() {
        remoteMode()
        val view = WatchPartyChat.View(Any(), WatchPartyChat.Device.TV, WatchPartyChat.Mode.ON,
            List(8) { WatchPartyChat.Line("Message ${it + 1}", false, it.toLong()) })
        var hidden by mutableStateOf<Any?>(null)
        var muted = false
        val back = FocusRequester()
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(1f, 1f)) {
                VortXTheme(useProfileTheme = false) {
                    val sidebar = WatchPartySidebar(view, true, view.sidebarExpanded(hidden),
                        onExpanded = { hidden = if (it) null else view.ticket },
                        onMute = { muted = true }, composer = { error("No TV keyboard") })
                    PartyPlayerFrame(Modifier.width(960.dp).height(360.dp), Modifier, sidebar,
                        remember { FocusRequester() }, back, {}) {
                        androidx.compose.material3.Button(modifier = Modifier.focusRequester(back), onClick = {}) {
                            androidx.compose.material3.Text("Video controls")
                        }
                    }
                }
            }
        }
        val hide = compose.onNodeWithContentDescription("Hide party chat")
        val show = compose.onNodeWithContentDescription("Show party chat")
        val mute = compose.onNodeWithContentDescription("Mute and clear chat")
        compose.onNodeWithText("Send from your paired phone.").assertIsDisplayed()
        hide.assertIsDisplayed().performSemanticsAction(SemanticsActions.RequestFocus)
        hide.assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        for (index in 8 downTo 1) {
            val row = compose.onNodeWithText("Member · Message $index").assertIsFocused().assertIsDisplayed()
            if (index > 1) row.performKeyInput { pressKey(Key.DirectionDown) }
        }
        input.sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
        compose.waitForIdle()
        show.assertIsDisplayed().assertIsFocused()
        mute.assertDoesNotExist()
        compose.onNodeWithText("Member · Message 1").assertDoesNotExist()
        compose.runOnIdle { assertTrue(!muted && hidden === view.ticket) }
        show.remoteSelect()
        hide.assertIsFocused().assertIsDisplayed().performKeyInput { pressKey(Key.DirectionLeft) }
        compose.onNodeWithText("Video controls").assertIsFocused()
        mute.performSemanticsAction(SemanticsActions.RequestFocus).remoteSelect()
        compose.runOnIdle { assertTrue(muted && requests.isEmpty()) }
    }

    @Test fun narrowPlayerKeepsSecureChatBelowVideoAndNoControlsWithoutAParty() {
        val view = WatchPartyChat.View(Any(), WatchPartyChat.Device.PHONE, WatchPartyChat.Mode.ON,
            listOf(WatchPartyChat.Line("【Ria】 Here", false, 0L)))
        var present by mutableStateOf(false)
        var expanded by mutableStateOf(true)
        var mounts = 0
        lateinit var window: android.view.Window
        val secure = android.view.WindowManager.LayoutParams.FLAG_SECURE
        compose.setContent {
            window = checkNotNull(LocalContext.current.findActivity()).window
            CompositionLocalProvider(LocalDensity provides Density(1f, 1f)) {
                VortXTheme(useProfileTheme = false) {
                    val sidebar = if (!present) null else WatchPartySidebar(view, false, expanded,
                        onExpanded = { expanded = it }, onMute = { error("Closing must not mute") },
                        composer = { androidx.compose.material3.Text("Composer") })
                    PartyPlayerFrame(Modifier.width(320.dp).height(620.dp), Modifier, sidebar,
                        remember { FocusRequester() }, null, {}) {
                        androidx.compose.runtime.DisposableEffect(Unit) { mounts++; onDispose {} }
                        Box(Modifier.matchParentSize().testTag("video"))
                    }
                }
            }
        }
        val hide = compose.onNodeWithContentDescription("Hide party chat")
        val show = compose.onNodeWithContentDescription("Show party chat")
        hide.assertDoesNotExist()
        show.assertDoesNotExist()
        var before = false
        compose.runOnIdle { before = window.attributes.flags and secure != 0; present = true }
        val video = compose.onNodeWithTag("video").fetchSemanticsNode().boundsInRoot
        assertTrue(hide.assertIsDisplayed().fetchSemanticsNode().boundsInRoot.top >= video.bottom)
        compose.onNodeWithText("Composer").assertIsDisplayed()
        compose.runOnIdle { assertTrue(window.attributes.flags and secure != 0) }
        hide.performClick()
        show.assertIsDisplayed()
        compose.onNodeWithText("Composer").assertDoesNotExist()
        show.performClick()
        hide.assertIsDisplayed()
        compose.runOnIdle { present = false }
        hide.assertDoesNotExist()
        show.assertDoesNotExist()
        compose.runOnIdle {
            assertEquals(1, mounts)
            assertEquals(before, window.attributes.flags and secure != 0)
            assertTrue(requests.isEmpty())
        }
    }

    @Test fun toolbarKeepsOneNamedActionAndCentersTheLogoAcrossWidths() {
        var page by mutableStateOf("Home")
        var width by mutableStateOf(320.dp)
        var scale by mutableStateOf(1f)
        var eligible by mutableStateOf(true)
        lateinit var party: WatchPartyRoom
        compose.setContent {
            val scope = rememberCoroutineScope()
            party = remember { WatchPartyRoom(session, WatchPartySearch(scope) { _, _ -> emptyMap() }) { eligible } }
            CompositionLocalProvider(LocalDensity provides Density(1f, scale)) {
                VortXTheme(useProfileTheme = false) {
                    Box(Modifier.width(width).testTag("phone-bar")) {
                        CinemaCompactTopBar(page, party.takeIf { eligible }) {}
                    }
                }
            }
        }
        val icon = compose.onNodeWithContentDescription("Watch Party")
        fun checkBar() {
            val action = icon.assertIsDisplayed().assertHasClickAction().fetchSemanticsNode().boundsInRoot
            val profile = compose.onNodeWithContentDescription("Switch Profile").fetchSemanticsNode().boundsInRoot
            val mark = compose.onNodeWithContentDescription("VortX").assertIsDisplayed().fetchSemanticsNode()
            assertEquals(page, mark.config[SemanticsProperties.PaneTitle])
            val logo = mark.boundsInRoot
            val bar = compose.onNodeWithTag("phone-bar").fetchSemanticsNode().boundsInRoot
            assertTrue(action.width >= 48 && action.height >= 48)
            assertTrue(logo.right <= action.left && action.right <= profile.left)
            assertTrue(kotlin.math.abs(logo.center.x - bar.center.x) <= 2)
            compose.onNodeWithText("Watch Party").assertDoesNotExist()
        }
        for (name in listOf("Home", "Discover", "Live TV", "Library", "Search", "Settings")) {
            compose.runOnIdle { page = name }
            checkBar()
        }
        icon.performClick()
        val original = compose.runOnIdle {
            assertTrue(party.showing)
            width = 384.dp
            party
        }
        checkBar()
        compose.runOnIdle {
            assertTrue(original === party && party.showing)
            scale = 2f
            width = 240.dp
        }
        checkBar()
        compose.runOnIdle { eligible = false }
        icon.assertDoesNotExist()
        compose.onNodeWithContentDescription("Switch Profile").assertIsDisplayed()
        compose.runOnIdle { assertEquals(0, checks); assertTrue(requests.isEmpty()) }
    }

    @OptIn(ExperimentalTestApi::class)
    @Test fun tvRailKeepsSettingsReachableAndOpensTheRoomWithoutChangingTabs() {
        remoteMode()
        var height by mutableStateOf(540.dp)
        var eligible by mutableStateOf(true)
        var selected: TvDestination? = null
        lateinit var party: WatchPartyRoom
        compose.setContent {
            val scope = rememberCoroutineScope()
            party = remember { WatchPartyRoom(session, WatchPartySearch(scope) { _, _ -> emptyMap() }) { eligible } }
            CompositionLocalProvider(LocalDensity provides Density(1f, 1f)) {
                VortXTheme(useProfileTheme = false) {
                    Box(Modifier.height(height)) {
                        TvNavRail(TvDestination.entries, TvDestination.HOME, party.takeIf { eligible }) { selected = it }
                    }
                }
            }
        }
        val settings = compose.onNodeWithText("Settings")
        val action = compose.onNodeWithText("Watch Party")
        compose.onNodeWithText("Home").performSemanticsAction(SemanticsActions.RequestFocus)
        for (tab in TvDestination.entries.dropLast(1)) {
            compose.onNodeWithText(tab.label).assertIsFocused().performKeyInput { pressKey(Key.DirectionDown) }
        }
        settings.assertIsFocused().assertIsDisplayed().performKeyInput { pressKey(Key.DirectionDown) }
        action.assertIsFocused().assertIsDisplayed().performKeyInput { pressKey(Key.DirectionUp) }
        settings.assertIsFocused().remoteSelect()
        compose.runOnIdle {
            assertEquals(TvDestination.SETTINGS, selected)
            assertTrue(!party.showing)
            height = 720.dp
        }
        settings.performSemanticsAction(SemanticsActions.RequestFocus).performKeyInput { pressKey(Key.DirectionDown) }
        action.assertIsFocused().assertIsDisplayed().remoteSelect()
        compose.runOnIdle {
            assertTrue(party.showing)
            assertEquals(TvDestination.SETTINGS, selected)
            assertEquals(0, checks)
            assertTrue(requests.isEmpty())
            eligible = false
        }
        action.assertDoesNotExist()
        settings.assertIsDisplayed()
    }

    @Test fun tvQuickActionsKeepPartyBesideSurpriseWithReadableFocus() {
        remoteMode()
        lateinit var party: WatchPartyRoom
        lateinit var surprise: String
        var picks = 0
        compose.setContent {
            val scope = rememberCoroutineScope()
            party = remember { WatchPartyRoom(session, WatchPartySearch(scope) { _, _ -> emptyMap() }) { true } }
            surprise = stringResource(R.string.home_surprise_pick)
            CompositionLocalProvider(LocalDensity provides Density(1f, 1f)) {
                VortXTheme(useProfileTheme = false) { TvHomeQuickActions(party) { picks++; false } }
            }
        }
        val shuffle = compose.onNodeWithText(surprise)
        val action = compose.onNodeWithText("Watch Party")
        val left = shuffle.assertIsDisplayed().fetchSemanticsNode().boundsInRoot
        val right = action.assertIsDisplayed().assertHasClickAction().fetchSemanticsNode().boundsInRoot
        assertTrue(right.left >= left.right && right.center.y in left.top..left.bottom)
        shuffle.performSemanticsAction(SemanticsActions.RequestFocus).remoteSelect()
        val afterError = action.fetchSemanticsNode().boundsInRoot
        assertTrue(afterError.center.y in left.top..left.bottom)
        input.sendKeyDownUpSync(KeyEvent.KEYCODE_DPAD_RIGHT)
        action.assertIsFocused()
        val layouts = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText("Watch Party", useUnmergedTree = true)
            .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(Color.White, layouts.single().layoutInput.style.color)
        action.remoteSelect()
        compose.runOnIdle {
            assertTrue(party.showing)
            assertEquals(1, picks)
            assertEquals(0, checks)
            assertTrue(requests.isEmpty())
        }
    }

    @Test fun brightChatUsesDarkInkAndOnlyActiveControlsReachEightyPercent() {
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                val controls = Color.White.copy(alpha = 0.10f)
                val palette = VortXTheme.colors.copy(accent = Color.White, control = controls)
                CompositionLocalProvider(LocalVortXColors provides palette, LocalGlassOpaque provides false) {
                    PartyChatContent(expanded = false) {
                        assertEquals(controls, VortXTheme.colors.control)
                    }
                    PartyChatContent {
                        val expected = Color.White.copy(alpha = 3f / 7f)
                        assertEquals(expected, VortXTheme.colors.control)
                        assertEquals(Color.Black, VortXTheme.colors.textPrimary)
                        assertEquals(Color.Black, androidx.compose.material3.MaterialTheme.colorScheme.onSurface)
                        PartyChatLines(listOf(WatchPartyChat.Line("Bright theme", false, 1L)), tv = false)
                    }
                    assertEquals(controls, VortXTheme.colors.control)
                }
            }
        }
        val layouts = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText("Member · Bright theme").assertIsDisplayed()
            .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(Color.Black, layouts.single().layoutInput.style.color)
    }

    @Test fun focusedPartyTextOverridesTheThemeForContrast() {
        remoteMode()
        compose.setContent {
            VortXTheme(useProfileTheme = false) {
                val scheme = androidx.compose.material3.MaterialTheme.colorScheme
                val expected = if (com.vortx.android.ui.theme.rememberGlassOpaque()) VortXTheme.colors.surface1
                    else VortXTheme.colors.accent.copy(alpha = 0.10f)
                assertEquals(expected, VortXTheme.colors.control)
                assertEquals(expected, scheme.surface)
                assertEquals(expected, scheme.surfaceContainer)
                assertEquals(expected, scheme.surfaceContainerHigh)
                assertEquals(expected, scheme.surfaceContainerHighest)
                WatchPartyButton(session) {}
            }
        }
        val button = compose.onNodeWithText("Watch Party")
        button.performSemanticsAction(SemanticsActions.RequestFocus).assertIsFocused()
        val layouts = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText("Watch Party", useUnmergedTree = true)
            .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(Color.White, layouts.single().layoutInput.style.color)
        assertEquals(VortXGlass.inkShadow, layouts.single().layoutInput.style.shadow)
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
        remoteMode()
        compose.onNodeWithText("Review invite").performScrollTo()
            .performSemanticsAction(SemanticsActions.RequestFocus).remoteSelect()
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
        remoteMode()
        television = true
        compose.setContent { WatchPartyPanel(session, "Example") {} }
        compose.onNodeWithText("Join a party").performScrollTo()
            .performSemanticsAction(SemanticsActions.RequestFocus).remoteSelect()
        compose.onNodeWithText("Pair by phone").assertIsFocused()
        compose.runOnIdle { assertTrue(requests.isEmpty()) }
        compose.onNodeWithText("Pair by phone").performScrollTo().remoteSelect()
        compose.onNodeWithText("Cancel pairing").remoteSelect()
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
