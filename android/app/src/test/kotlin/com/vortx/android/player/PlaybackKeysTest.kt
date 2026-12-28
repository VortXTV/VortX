package com.vortx.android.player

import android.view.KeyEvent
import com.vortx.android.profile.LayoutMemoryPreferences
import org.junit.Assert.*
import org.junit.Test

class PlaybackKeysTest {
    private val key = PlaybackKey.K
    private val tap = PlaybackAction.MUTE
    private val hold = PlaybackAction.INFO
    private val pair = KeyAssignment(tap, hold)
    private val custom = PlaybackKeys.Default.edit(key, pair)
    private val calls = mutableListOf<PlaybackAction>()
    private val presses = PlaybackPresses { calls.add(it) }

    private fun event(at: Long, down: Boolean, start: Long = 0, device: Int = 1, code: PlaybackKey = key,
                      assignment: KeyAssignment? = pair, repeat: Boolean = false, cancelled: Boolean = false,
                      allowed: Boolean = true) =
        presses.key(device, code, start, at, down, repeat, cancelled, assignment, allowed)

    @Test fun unchangedKeysKeepTheirOriginalDownAndRepeatPath() {
        assertTrue(PlaybackKeys.Default.overrides.isEmpty())
        assertNull(event(0, true, assignment = null))
        assertNull(event(520, true, assignment = null, repeat = true))
        assertNull(event(600, false, assignment = null))
        assertNull(presses.next)
        assertTrue(calls.isEmpty())
        PlaybackKey.entries.forEach { k ->
            assertEquals(KeyAssignment(k.default), PlaybackKeys.Default[k])
            assertEquals(PlaybackKeys.Default, PlaybackKeys.Default.edit(k, pair).edit(k, KeyAssignment(k.default)))
        }
    }

    @Test fun shortOrLongFiresOnceEvenAtThresholdOrWithALateClock() {
        assertEquals(true, event(0, true))
        assertEquals(500L, presses.next)
        assertEquals(true, event(300, true, repeat = true))
        presses.tick(499)
        assertTrue(calls.isEmpty())
        assertEquals(true, event(499, false))
        assertNull(presses.next)
        assertEquals(listOf(tap), calls)
        event(600, true, start = 600)
        presses.tick(1100)
        presses.tick(1200)
        event(1300, true, start = 600, repeat = true)
        assertEquals(true, event(1400, false, start = 600))
        event(1500, true, start = 1500)
        event(2000, false, start = 1500)
        presses.tick(2100)
        assertEquals(listOf(tap, hold, hold), calls)
    }

    @Test fun tapOnlyIsImmediateAndCancelledOrOrphanEdgesAreSilent() {
        event(0, true, assignment = KeyAssignment(tap))
        assertEquals(listOf(tap), calls)
        event(50, true, repeat = true)
        event(90, false)
        event(100, false)
        event(150, true, start = 100, repeat = true)
        event(200, true, start = 200)
        event(210, false, start = 200, cancelled = true)
        event(300, true, start = 300, allowed = false)
        event(400, false, start = 300)
        presses.tick(1000)
        assertEquals(listOf(tap), calls)
    }

    @Test fun focusLossRevocationAndLateReleasesDoNotFollowTheNextPress() {
        event(0, true)
        presses.cancel()
        assertNull(presses.next)
        assertEquals(true, event(150, false, assignment = null))
        event(200, true, start = 200)
        event(300, true, start = 300)
        event(310, false, start = 200)
        event(330, false, start = 300)
        assertEquals(listOf(tap), calls)
        event(400, true, start = 400)
        event(450, false, start = 400, allowed = false)
        event(500, true, start = 500)
        event(550, false, start = 500, assignment = KeyAssignment(hold))
        presses.tick(1500)
        assertEquals(listOf(tap), calls)
    }

    @Test fun multipleDevicesAndSimultaneousKeysRemainIndependent() {
        event(0, true)
        event(0, true, device = 2)
        event(0, true, device = 2, code = PlaybackKey.PAD_X)
        presses.cancel(device = 1)
        event(150, false, device = 2)
        presses.tick(500)
        event(700, false)
        event(750, false, device = 2, code = PlaybackKey.PAD_X)
        assertEquals(listOf(tap, hold), calls)
    }

    @Test fun aHoldOpeningASheetCancelsAnyOtherDueActions() {
        lateinit var router: PlaybackPresses
        router = PlaybackPresses { calls.add(it); router.cancel() }
        for (device in 1..2) router.key(device, key, 0, 0, true, false, false, pair, true)
        router.tick(500)
        assertEquals(listOf(hold), calls)
        assertNull(router.next)
    }

    @Test fun navigationCancelsAllPendingHoldsAndStillReleasesTheirButtons() {
        for (code in listOf(KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_BUTTON_B)) {
            event(0, true)
            event(0, true, code = PlaybackKey.PAD_X, device = 2)
            presses.navigationDown(code)
            assertNull(presses.next)
            presses.tick(800)
            assertEquals(true, event(801, false))
            assertEquals(true, event(802, false, code = PlaybackKey.PAD_X, device = 2))
            assertTrue(calls.isEmpty())
        }
        event(900, true, start = 900)
        presses.navigationDown(KeyEvent.KEYCODE_K)
        event(950, false, start = 900)
        assertEquals(listOf(tap), calls)
    }

    @Test fun mappingCanAliasAnotherKeyButNeverDuplicatesBothPressesOnOneKey() {
        val alias = custom.edit(PlaybackKey.MEDIA_TOGGLE, pair)
        assertTrue(alias.conflicts.isEmpty())
        assertEquals(alias, PlaybackKeys.decode(alias.encode()))
        assertEquals(setOf(key), alias.edit(key, KeyAssignment(tap, tap)).conflicts)
        assertEquals(custom, alias.reset(PlaybackKey.MEDIA_TOGGLE))
        assertEquals(PlaybackKeys.Default, custom.reset(key))
        for (bad in listOf(null, "", "v2:K=MUTE/INFO", "v1:BACK=MUTE/INFO", "v1:K=MUTE/MUTE",
            "v1:K=UNKNOWN/INFO", "v1:K/MUTE=INFO", "v1:K=MUTE/INFO,K=INFO/MUTE", "v1:" + "K=MUTE/INFO,".repeat(500))) {
            assertEquals(bad, PlaybackKeys.Default, PlaybackKeys.decode(bad))
        }
    }

    @Test fun aFullLayoutAndTapOnlyButtonsSurvivePersistenceWithoutAddingPhantomHolds() {
        val keys = PlaybackKey.entries.fold(PlaybackKeys.Default) { result, button ->
            result.edit(button, KeyAssignment(PlaybackAction.PREVIOUS_EPISODE, PlaybackAction.NEXT_EPISODE))
        }
        assertEquals(keys, PlaybackKeys.decode(keys.encode()))
        val immediate = keys.edit(PlaybackKey.PAD_Y, KeyAssignment(PlaybackAction.SKIP))
        assertEquals(immediate, PlaybackKeys.decode(immediate.encode()))
        assertNull(PlaybackKeys.decode(immediate.encode())[PlaybackKey.PAD_Y].hold)
    }

    @Test fun disconnectAndOldRepeatsCannotActivateANewController() {
        event(0, true, code = PlaybackKey.PAD_X)
        presses.disconnect(1)
        assertNull(presses.next)
        event(700, true, code = PlaybackKey.PAD_X, repeat = true)
        event(740, false, code = PlaybackKey.PAD_X)
        event(800, true, start = 800, code = PlaybackKey.PAD_X)
        event(810, false, code = PlaybackKey.PAD_X)
        event(840, false, start = 800, code = PlaybackKey.PAD_X)
        assertEquals(listOf(tap), calls)
    }

    @Test fun onlyPhysicalSupportedKeysAreAssignableAndControllerOptInIsRespected() {
        fun resolve(code: Int, keyboard: Boolean = false, pad: Boolean = false, enabled: Boolean = false,
                    physical: Boolean = true, plain: Boolean = true) =
            playbackKey(code, keyboard, pad, enabled, physical, plain)
        for (code in listOf(KeyEvent.KEYCODE_BACK, KeyEvent.KEYCODE_ESCAPE, KeyEvent.KEYCODE_HOME, KeyEvent.KEYCODE_POWER,
            KeyEvent.KEYCODE_VOLUME_DOWN, KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER,
            KeyEvent.KEYCODE_BUTTON_A, KeyEvent.KEYCODE_BUTTON_B, KeyEvent.KEYCODE_BUTTON_R2, KeyEvent.KEYCODE_PROG_RED,
            KeyEvent.KEYCODE_R, KeyEvent.KEYCODE_MENU, KeyEvent.KEYCODE_TAB)) {
            assertNull(resolve(code, keyboard = true))
            assertNull(resolve(code, pad = true, enabled = true))
        }
        assertNull(resolve(key.code))
        assertNull(resolve(key.code, keyboard = true, plain = false))
        assertNull(resolve(key.code, keyboard = true, physical = false))
        assertNull(resolve(PlaybackKey.PAD_X.code, pad = true))
        assertNull(resolve(PlaybackKey.PAD_X.code, keyboard = true, enabled = true))
        assertEquals(key, resolve(key.code, keyboard = true))
        assertEquals(PlaybackKey.PAD_X, resolve(PlaybackKey.PAD_X.code, pad = true, enabled = true))
        assertEquals(PlaybackKey.MEDIA_TOGGLE, resolve(KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE))
        assertEquals(PlaybackKey.entries.size, PlaybackKey.entries.map { it.code }.distinct().size)
        for (button in PlaybackKey.entries.filter { it.group == KeyGroup.KEYBOARD }) {
            assertEquals(playerKeyboardShortcut(button.code, true, true, true, true), button.default.keyboard)
        }
    }

    @Test fun remappedHintsUseTheRealControllerGlyphAndRemoveTheOldAction() {
        val context = GamepadContext(false, 0, 90000, emptyList(), false, false, true, 10000, 10000)
        val layout = custom.edit(PlaybackKey.PAD_Y, pair)
        fun GamepadContext.rows(keys: PlaybackKeys) = hints(ControllerGlyphFamily.DUALSENSE, keys) { id, args ->
            (listOf(id) + args.toList()).joinToString()
        }
        val original = context.rows(PlaybackKeys.Default).single { it.second == "Triangle" }
        val updated = context.rows(layout)
        assertFalse(original in updated)
        assertEquals(2, updated.count { "Triangle" in it.second })
        assertTrue(context.copy(live = true).rows(layout.edit(PlaybackKey.PAD_Y, KeyAssignment(PlaybackAction.BACK)))
            .none { "Triangle" in it.second })
    }

    @Test fun profileStorageIsIsolatedAndRejectsStaleOrConflictingSavesAndRetiredReads() {
        val file = LayoutMemoryPreferences()
        val first = CaptionViewer(requireNotNull(CaptionViewer.key("account", "viewer")), 1, Any(), Any())
        var current: CaptionViewer? = first
        fun store() = PlayerControlStore(file, current) { current }
        val original = store()
        val concurrent = store()
        assertFalse(original.saveKeys(custom.edit(key, KeyAssignment(tap, tap))))
        assertTrue(original.saveKeys(custom))
        assertFalse(concurrent.saveKeys(PlaybackKeys.Default))
        assertEquals(custom, concurrent.reloadKeys())
        assertFalse(concurrent.saveKeys(PlaybackKeys.Default, expected = PlaybackKeys.Default))
        assertEquals(custom, store().keys.value)
        assertTrue(original.currentKeys(custom))
        assertFalse(file.all.keys.single().contains("viewer"))
        for (next in listOf(null, first.copy(generation = 2), first.copy(mount = Any()), first.copy(selection = Any()))) {
            current = next
            assertFalse(original.currentKeys(custom))
            assertNull(original.reloadKeys())
            assertFalse(original.saveKeys(PlaybackKeys.Default))
            if (next == null) {
                assertFalse(store().saveKeys(custom))
                assertEquals(PlaybackKeys.Default, store().keys.value)
            }
        }
        current = first.copy(key = requireNotNull(CaptionViewer.key("account", "other")))
        assertEquals(PlaybackKeys.Default, store().keys.value)
        assertTrue(store().saveKeys(custom))
        forgetPlayerControls(file, "other", "account")
        assertEquals(PlaybackKeys.Default, store().keys.value)
        current = first
        original.retire()
        assertFalse(original.currentKeys(custom))
        assertFalse(original.saveKeys(PlaybackKeys.Default))
        assertEquals(custom, store().keys.value)
        assertTrue(store().saveKeys(PlaybackKeys.Default))
        assertTrue(file.all.isEmpty())
    }
}
