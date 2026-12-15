package com.vortx.android.player

import com.vortx.android.profile.LayoutMemoryPreferences
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class SavedSoundPresetTest {
    private val file = LayoutMemoryPreferences()
    private val first = CaptionViewer(checkNotNull(CaptionViewer.key("account-a", "viewer-a")), 7, Any(), Any())
    private var viewer: CaptionViewer? = first
    private var state = SessionAudioPresetState(SessionAudioPreset.NIGHT, SessionAudioPresetAvailability.READY)
    private var active = true
    private var inAdmission = false
    private val selections = mutableListOf<SessionAudioPreset>()

    private fun panel() = SavedSoundPreset(file, requireNotNull(viewer), requireNotNull(state.selected),
        { viewer }, { state }, { action ->
            inAdmission = true
            try { active && action() } finally { inAdmission = false }
        }, {})
    private fun choose(preset: SessionAudioPreset) {
        assertFalse("Native selection must run outside the owner lock", inAdmission)
        selections += preset
    }

    @Test fun userSavesOneObservedPresetAndExplicitlyRecallsItAfterSessionReset() {
        val initial = panel()
        assertNull(initial.saved)
        assertFalse(initial.recall(::choose))
        assertTrue(initial.save())
        assertEquals(mapOf("sound.v1." + first.key to "NIGHT"), file.all)
        assertTrue(selections.isEmpty())
        state = state.copy(selected = SessionAudioPreset.NORMAL)
        val reopened = panel()
        assertEquals(SessionAudioPreset.NIGHT, reopened.saved)
        assertTrue(selections.isEmpty())
        assertTrue(reopened.recall(::choose))
        assertEquals(listOf(SessionAudioPreset.NIGHT), selections)
        // A rejected request cannot update the actual selection or the slot optimistically.
        assertEquals(SessionAudioPreset.NORMAL, state.selected)
        assertTrue(reopened.save())
        assertFalse(reopened.clear())
        assertFalse(reopened.recall(::choose))
        assertEquals(SessionAudioPreset.NORMAL, panel().saved)
        assertTrue(panel().clear())
        assertTrue(file.all.isEmpty())
        assertEquals(1, selections.size)
    }

    @Test fun aRetiredPanelOrViewerCannotReadChangeOrApplyAnotherViewersSlot() {
        assertTrue(panel().save())
        state = state.copy(selected = SessionAudioPreset.DIALOGUE)
        val opened = panel()
        fun refused() {
            assertFalse(opened.save())
            assertFalse(opened.clear())
            assertFalse(opened.recall(::choose))
            assertTrue(selections.isEmpty())
        }
        for (other in listOf(first.copy(key = checkNotNull(CaptionViewer.key("account-a", "viewer-b"))),
            first.copy(key = checkNotNull(CaptionViewer.key("account-b", "viewer-a"))),
            first.copy(key = checkNotNull(CaptionViewer.key("signed-out", "viewer-a"))))) {
            viewer = other
            assertNull(panel().saved)
            refused()
        }
        for (other in listOf(null, first.copy(selection = Any()), first.copy(mount = Any()), first.copy(generation = 8))) {
            viewer = other
            refused()
        }
        viewer = first
        active = false
        refused()
        active = true
        opened.retire()
        refused()
        assertEquals(SessionAudioPreset.NIGHT, panel().saved)
    }

    @Test fun staleReceiptAndUnsupportedOutputNeverReadAsAnAvailablePreset() {
        assertTrue(panel().save())
        state = state.copy(selected = SessionAudioPreset.DIALOGUE)
        val opened = panel()
        for (availability in SessionAudioPresetAvailability.entries) {
            state = if (availability == SessionAudioPresetAvailability.READY) state.copy(selected = null, availability = availability)
                else SessionAudioPresetState(SessionAudioPreset.DIALOGUE, availability)
            assertNull(state.saveablePreset())
            assertFalse(opened.save())
            assertFalse(opened.clear())
            assertFalse(opened.recall(::choose))
        }
        state = SessionAudioPresetState(SessionAudioPreset.NORMAL, SessionAudioPresetAvailability.READY)
        assertFalse(opened.save())
        assertFalse(opened.recall(::choose))
        assertTrue(selections.isEmpty())
        assertEquals(SessionAudioPreset.NIGHT, panel().saved)
    }

    @Test fun invalidValuesAreIgnoredAndOnlyRemovingTheProfileDeletesItsSoundChoice() {
        file.edit().putString("sound.v1." + first.key, "other").putString(first.key, "captions").apply()
        assertNull(panel().saved)
        assertTrue(panel().save())
        assertEquals("captions", file.getString(first.key, null))
        forgetCaptionLooks(file, "viewer-a", "account-a")
        forgetSavedSoundPreset(file, "viewer-a", "account-b")
        assertEquals(SessionAudioPreset.NIGHT, panel().saved)
        forgetSavedSoundPreset(file, "viewer-a", "account-a")
        assertNull(panel().saved)
    }

    @Test fun tvPicksDismissBeforeTheFocusedActionDisablesWhilePhonePicksStayOpen() {
        val chrome = File("src/main/kotlin/com/vortx/android/player/PlayerChrome.kt").readText()
        val options = chrome.substringAfter("private fun savedSoundPresetOptions(").substringBefore("private fun audioSyncOptions(")
        assertTrue("val isTvPlayer = LocalPlayerChromeIsTv.current" in options)
        for (action in listOf("save()", "recall(onSelect)", "clear()")) {
            assertTrue(action, "dismissOnPick = isTvPlayer, onPick = { slot.$action }" in options)
        }
        val panel = chrome.substringAfter("ControlSheet.AUDIO_SETTINGS ->").substringBefore("ControlSheet.SPEED ->")
        assertTrue("onDismiss = { openSheet = ControlSheet.NONE }" in panel)
        assertTrue("if (isTvPlayer && controlsVisible && openSheet == ControlSheet.NONE)" in chrome)
        assertTrue("focusTarget.requestFocus()" in chrome)
    }

    @Test fun bothPlayersUseTheGuardedSoundPanelAndTheFileStaysLocal() {
        val root = File("src/main/kotlin/com/vortx/android")
        for (host in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            assertTrue(File(root, host).readText().contains("PlayerScreen("))
        }
        val screen = File(root, "player/PlayerScreen.kt").readText()
        val slot = screen.substringAfter("val savedSoundPreset = rememberSavedSoundPreset(").substringBefore("val serverFile =")
        assertTrue("soundPanelActive()" in slot && "withCurrentSubtitleOwnerState" in slot)
        assertTrue("savedSoundPreset = savedSoundPreset" in screen)
        val chrome = File(root, "player/PlayerChrome.kt").readText().substringAfter("ControlSheet.AUDIO_SETTINGS ->")
            .substringBefore("ControlSheet.SPEED ->")
        assertTrue("savedSoundPresetOptions(savedSoundPreset, onSelectSessionAudioPreset)" in chrome)
        assertTrue(File(root, "profile/ProfileStore.kt").readText().substringAfter("nativeGateway).remove(profile.id)")
            .contains("forgetSavedSoundPreset("))
        for (name in listOf("backup_rules", "data_extraction_rules")) {
            val policy = File("src/main/res/xml/$name.xml").readText()
            assertTrue("<exclude domain=\"sharedpref\" path=\"vortx_caption_looks.xml\"" in policy)
        }
    }
}
