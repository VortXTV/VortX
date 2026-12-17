package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android player wires the shared time label helpers (rank 14): the label cycles Total, Time left and Ends at on
 * phone and TV, the clock shows when it is turned on, a phone or tablet plays faster while the picture is held and
 * seeks with a mouse wheel, and Settings on phone and TV write the same device-local keys. Real source joins, not
 * Compose or framework execution.
 */
class PlayerTimeLabelWiringTest {
    private val screen = source("player/PlayerScreen.kt")
    private val chrome = source("player/PlayerChrome.kt")
    private val gestures = source("player/PlayerGestures.kt")
    private val timeChrome = source("player/PlayerTimeChrome.kt")
    private val parity = source("player/PlayerParitySettings.kt")
    private val phoneSettings = source("ui/screens/PlaybackSettingsScreen.kt")
    private val tvSettings = source("ui/tv/TvSettingsScreen.kt")

    @Test fun `the settings live in the shared settings file under the shared keys`() {
        val store = body(parity, "object PlayerTimeLabelSettings {")
        listOf("KEY_TIME_LABEL_MODE", "KEY_SHOW_CLOCK", "KEY_HOLD_SPEED").forEach { key ->
            assertTrue("$key is read and written", Regex("PlayerTimeLabel\\.$key").findAll(store).count() >= 2)
        }
        listOf("parseTimeLabelMode(", "parseShowClock(", "parseHoldSpeed(").forEach { parse ->
            assertTrue("a stored value goes through $parse", store.contains("PlayerTimeLabel.$parse"))
        }
        assertTrue(store.contains("parityPrefs(context)"))
    }

    @Test fun `the transport label cycles the modes, stores the choice and follows the playing speed`() {
        val bar = body(chrome, "private fun TransportBar(")
        assertTrue(bar.contains("PlayerTimeLabelButton("))
        assertTrue(bar.contains("rate = rate,"))
        assertTrue(bar.contains("skipBands = skipBands,"))
        assertFalse("the end of the bar no longer prints the bare duration", bar.contains("text = formatTime(duration),"))
        assertTrue(chrome.contains("rate = speed,"))
        val button = body(timeChrome, "internal fun PlayerTimeLabelButton(")
        assertTrue(button.contains("PlayerTimeLabel.timeLabel("))
        assertTrue(button.contains("PlayerTimeLabel.nextTimeLabelMode(mode)"))
        assertTrue(button.contains("PlayerTimeLabelSettings.setMode(context, next)"))
        assertTrue("the label is a button TalkBack can name and press", button.contains("role = Role.Button"))
        assertTrue(button.contains("stateDescription = modeName"))
        assertTrue(button.contains("contentDescription = PlayerTimeChrome.spoken(label)"))
        assertTrue("a press keeps the controls up", button.contains("onInteraction()"))
        assertTrue("Ends at keeps moving while paused",
            button.contains("rememberWallClockMs(PlayerTimeChrome.labelTickMs(mode))"))
    }

    @Test fun `on TV the label is a focus target below the scrubber, and Up still leads to the header`() {
        val bar = body(chrome, "private fun TransportBar(")
        assertTrue(bar.contains("val tvTimeLabelFocus = remember { FocusRequester() }"))
        assertTrue(bar.contains(".then(tvTimeLabelEntryModifier(isTvPlayer && tvHeaderFocus != null && duration > 0L, tvTimeLabelFocus))"))
        assertTrue(bar.contains("tvTransportControlModifier(isTvPlayer, tvHeaderFocus, requester = tvTimeLabelFocus)"))
        assertTrue(chrome.contains("Modifier.focusProperties { down = label }"))
        val button = body(timeChrome, "internal fun PlayerTimeLabelButton(")
        assertTrue("a focused label is visible from the sofa", button.contains("collectIsFocusedAsState()"))
    }

    @Test fun `the clock shows in the header when it is turned on`() {
        val header = body(chrome, "text = playable.title,", "ChromeIcon(")
        assertTrue(header.contains("PlayerClock("))
        val clock = body(timeChrome, "internal fun PlayerClock(")
        assertTrue(clock.contains("PlayerTimeLabelSettings.showClock(context)"))
        assertTrue(clock.contains("PlayerTimeLabel.clockLabel("))
        assertTrue(clock.contains("rememberWallClockMs(PlayerTimeChrome.CLOCK_TICK_MS)"))
        assertTrue(clock.contains("contentDescription = clock.accessibility"))
        assertTrue("the device's own 12 or 24 hour choice", timeChrome.contains("DateFormat.is24HourFormat(context)"))
    }

    @Test fun `the player surface holds for speed and seeks with the wheel only when it may`() {
        val call = body(screen, "PlayerTouchSurface(", "modifier = Modifier")
        assertTrue(call.contains("engine = engine,"))
        assertTrue(call.contains("userSpeed = speed,"))
        listOf("!controlsLocked", "!pip.isInPip", "!effectiveError", "!overlayOpen", "!currentPlayable.isLive",
            "playerState.durationMs > 0L").forEach { assertTrue("seekable without $it", call.contains(it)) }
        listOf("!isTvPlayer", "!playerState.isPaused").forEach { assertTrue("hold allowed without $it", call.contains(it)) }
        assertTrue(call.contains("partyState = partySession?.state,"))
        assertTrue(call.contains("onWheelSeekBy = seekByFromChrome,"))
        assertTrue(call.contains("wheelStepMs = seekStepMs,"))
        assertTrue(screen.contains("val seekByFromChrome: (Long) -> Unit = { showControls(); userSeekLocalBy(it) }"))
        assertTrue(screen.contains("onSeekBy = seekByFromChrome,"))
        assertEquals(1, Regex(Regex.escape("PlayerTouchSurface(")).findAll(screen).count())
        assertTrue("the credits band keeps its kind",
            screen.contains("SkipBand(seg.start, seg.end, skipBandColor(seg.kind), seg.kind.raw)"))
    }

    @Test fun `a hold restores the viewer's own speed when the finger lifts and never runs under TalkBack`() {
        val surface = body(gestures, "internal fun BoxScope.PlayerTouchSurface(")
        assertTrue(surface.contains("rememberTouchExplorationEnabled()"))
        assertTrue("a watch party keeps everyone at one speed", surface.contains("WatchPartyClientSession.UiState.Phase.CONNECTED"))
        assertTrue(surface.contains("seekable && holdable && !inParty"))
        assertTrue(surface.contains("PlayerHoldMath.holdSpeedFor("))
        assertTrue(surface.contains("PlayerTimeLabelSettings.holdSpeed(context)"))
        assertTrue(surface.contains("engine.setPlaybackSpeed(playing.value)"))
        assertTrue(surface.contains("HapticFeedbackType.LongPress"))
        assertTrue(surface.contains("HoldSpeedPill("))
        assertTrue(body(gestures, "internal fun Modifier.playerHoldToSpeed(", "\n\n")
            .contains("pointerInput(key) { detectPlayerHoldToSpeed(holdSpeedFor, onHoldStart, onHoldEnd) }"))
        val hold = body(gestures, "internal suspend fun PointerInputScope.detectPlayerHoldToSpeed(")
        assertTrue(hold.contains("PlayerHoldMath.holdDelayMs(viewConfiguration.longPressTimeoutMillis)"))
        assertTrue("the hold takes the press from the tap and drag layers", hold.contains("PointerEventPass.Initial"))
        assertTrue("a cancelled gesture never touches a closing engine", hold.contains("onHoldEnd(released)"))
        val pending = body(gestures, "private suspend fun AwaitPointerEventScope.awaitHoldBreak(")
        assertTrue(pending.contains("PlayerHoldMath.leftDeadZone("))
        assertTrue("another gesture that took the press ends the wait", pending.contains("PointerEventPass.Final"))
        val mpv = File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue("letting go after the engine closed is harmless",
            body(mpv, "override fun setPlaybackSpeed(speed: Float) {", "\n    }\n").contains("if (released.get()) return"))
        val pill = body(gestures, "internal fun BoxScope.HoldSpeedPill(")
        assertTrue(pill.contains("PlayerTimeLabel.holdPill("))
        assertTrue(pill.contains("liveRegion = LiveRegionMode.Polite"))
        val wheel = body(gestures, "internal fun Modifier.playerWheelSeek(")
        assertTrue(wheel.contains("PointerEventType.Scroll"))
        assertTrue(wheel.contains("PlayerWheelMath.step("))
    }

    @Test fun `phone settings offer all three rows and the TV settings offer the two the TV player has`() {
        assertTrue(phoneSettings.contains("showPlayerTime: Boolean = true"))
        listOf("setMode(appContext,", "setShowClock(appContext,", "setHoldSpeed(appContext,").forEach {
            assertTrue("phone writes $it", phoneSettings.contains("PlayerTimeLabelSettings.$it"))
        }
        assertTrue(phoneSettings.contains("PlayerTimeChrome.holdSpeedOptions(playerTimeWords())"))
        assertTrue(tvSettings.contains("PlaybackSettingsScreen(onBack = { route = TvSettingsRoute.ROOT }, modifier = modifier, showPlayerTime = false)"))
        assertTrue(tvSettings.contains("TvPlayerTimeLabelChoice("))
        assertTrue(tvSettings.contains("PlayerTimeLabelSettings.setShowClock(appContext, next)"))
        assertTrue(tvSettings.contains("PlayerTimeLabelSettings.setMode(context,"))
        assertFalse("the TV remote has no hold yet", tvSettings.contains("setHoldSpeed("))
        listOf("\"clock\"", "\"time label\"", "\"ends at\"").forEach { term ->
            assertTrue("TV settings search finds $term", tvSettings.contains(term))
        }
    }

    @Test fun `the Android strings say what the shared copy says`() {
        val xml = File("src/main/res/values/strings_player_time.xml").readText()
        val strings = Regex("<string name=\"([a-z_]+)\">([^<]*)</string>").findAll(xml)
            .associate { it.groupValues[1] to it.groupValues[2] }
        val shared = mapOf(
            "player_time_mode_total" to "MODE_TOTAL",
            "player_time_mode_remaining" to "MODE_REMAINING",
            "player_time_mode_ends_at" to "MODE_ENDS_AT",
            "player_time_setting_label" to "SETTING_TIME_LABEL",
            "player_time_setting_label_description" to "SETTING_TIME_LABEL_DESCRIPTION",
            "player_time_setting_clock" to "SETTING_CLOCK",
            "player_time_setting_clock_description" to "SETTING_CLOCK_DESCRIPTION",
            "player_time_setting_hold_speed" to "SETTING_HOLD_SPEED",
            "player_time_setting_hold_speed_description" to "SETTING_HOLD_SPEED_DESCRIPTION",
        )
        shared.forEach { (name, key) -> assertEquals(name, PlayerTimeLabel.COPY[key], strings[name]) }
        assertTrue(strings.containsKey("player_time_label_action"))
        val dashes = Regex("[\\u2013\\u2014]")
        listOf(xml, timeChrome, gestures).forEach { assertFalse(dashes.containsMatchIn(it)) }
    }

    private fun source(path: String) = File("src/main/kotlin/com/vortx/android/$path").readText()

    /** The text from [start] to the end of its top-level declaration; fails when [start] is missing. */
    private fun body(text: String, start: String, end: String = "\n}\n"): String {
        assertTrue("source has $start", text.contains(start))
        return text.substringAfter(start).substringBefore(end)
    }
}
