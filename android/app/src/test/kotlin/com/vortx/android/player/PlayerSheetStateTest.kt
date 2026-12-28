package com.vortx.android.player

import com.vortx.android.player.ControlSheet.*
import org.junit.Assert.*
import org.junit.Test

class PlayerSheetStateTest {
    private fun walk(vararg path: ControlSheet) {
        val sheets = PlayerSheetState()
        sheets.value = path.first()
        for (child in path.drop(1)) {
            sheets.openChild(sheets.page, child)
            assertEquals(child, sheets.value)
            assertNull(sheets.page.restore)
        }
        for (index in path.indices.reversed()) {
            val before = sheets.page
            sheets.back(before)
            assertEquals(path.getOrNull(index - 1) ?: NONE, sheets.value)
            assertEquals(path[index].takeIf { index > 0 }, sheets.page.restore)
            // A repeated event from the outgoing window cannot pop a second level.
            val after = sheets.page
            sheets.back(before)
            assertSame(after, sheets.page)
        }
    }

    @Test fun deeperSettingsAndTrackListsReturnToEachInvoker() {
        walk(MORE, PLAYER_SETTINGS, INFO, AUDIO, AUDIO_SETTINGS)
        walk(MORE, INFO, SUBTITLE, AUDIO, AUDIO_LANGUAGE)
        walk(SUBTITLE, SUBTITLE_SETTINGS, SUBTITLE_RATIO)
        walk(SUBTITLE, SUBTITLE_SETTINGS, SUBTITLE_LINE)
        walk(SUBTITLE, SUBTITLE_SETTINGS, SUBTITLE_EAR)
        walk(MORE, PLAYER_SETTINGS, SKIP_EDITOR)
        walk(MORE, PLAYER_SETTINGS, KEYBOARD_SHORTCUTS)
        walk(MORE, PLAYER_SETTINGS, GAMEPAD_SHORTCUTS)
        walk(MORE, PLAYER_SETTINGS, SLEEP)
        walk(MORE, PLAYER_SETTINGS, PICTURE_PREVIEWS)
        walk(MORE, PLAYER_SETTINGS, SHARE_QR)
        walk(MORE, BROWSE)
        walk(MORE, EDIT_CONTROLS)
        walk(MORE, JELLYFIN_VIDEO)
    }

    @Test fun directAndNestedRoutesAreDistinctIncludingErrorRecovery() {
        walk(QUALITY)
        walk(SOURCES, QUALITY)
        walk(MORE, QUALITY)
        walk(MORE, INFO, SOURCES, QUALITY)
        walk(SOURCES, SOURCE_AUDIO)
        walk(AUDIO)
        walk(INFO, AUDIO)
        walk(SLEEP)
        walk(VOLUME)
        walk(MORE, VOLUME)
    }

    @Test fun pendingActionsAreCancelledOnceBeforeRevealingTheParent() {
        for (child in listOf(JELLYFIN_VIDEO, JELLYFIN_PROGRESS, JELLYFIN_TEXT, SUBTITLE_EAR, SUBTITLE_LINE)) {
            val sheets = PlayerSheetState()
            val parent = if (child == SUBTITLE_LINE || child == SUBTITLE_EAR) SUBTITLE_SETTINGS else MORE
            sheets.value = parent
            sheets.openChild(sheets.page, child)
            val page = sheets.page
            var cancellations = 0
            repeat(2) {
                sheets.back(page) { active ->
                    assertEquals(child, active)
                    assertEquals(child, sheets.value)
                    cancellations++
                }
            }
            assertEquals(1, cancellations)
            assertEquals(parent, sheets.value)
        }
    }

    @Test fun replacementDuringCancellationKeepsTheNewOwner() {
        val sheets = PlayerSheetState()
        sheets.value = MORE
        sheets.openChild(sheets.page, JELLYFIN_VIDEO)
        sheets.back(sheets.page) { sheets.value = SOURCES }
        assertEquals(SOURCES, sheets.value)
        sheets.back(sheets.page)
        assertEquals(NONE, sheets.value)
    }

    @Test fun explicitCompletionAndReplacementNeverResurrectAnOldPage() {
        val sheets = PlayerSheetState()
        sheets.value = MORE
        sheets.openChild(sheets.page, PLAYER_SETTINGS)
        val oldParent = sheets.page
        sheets.openChild(oldParent, INFO)
        val oldChild = sheets.page
        sheets.value = NONE
        sheets.value = INFO
        sheets.back(oldChild)
        sheets.openChild(oldParent, SLEEP)
        assertEquals(INFO, sheets.value)
        assertNull(sheets.page.restore)
        sheets.back(sheets.page)
        assertEquals(NONE, sheets.value)
        sheets.value = SOURCES
        sheets.openChild(sheets.page, QUALITY)
        // Host-initiated entry into even the same panel is a new root.
        sheets.value = QUALITY
        sheets.back(sheets.page)
        assertEquals(NONE, sheets.value)
    }
}
