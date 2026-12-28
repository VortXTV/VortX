package com.vortx.android.ui.settings

import com.vortx.android.ui.settings.SettingsSlot.*
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SettingsOrderTest {
    private val slots = listOf(PROFILES, ACCOUNT, APPEARANCE, PLAYBACK, SOURCES, SERVICES, BACKUP)
    private val original = SettingsOrder.Default

    @Test fun pinMoveUnpinAndResetKeepTheNormalPosition() {
        val layout = original.pin(PLAYBACK).pin(SOURCES)
        assertEquals(listOf(PLAYBACK, SOURCES) + (slots - PLAYBACK - SOURCES), layout.rows(slots))
        val moved = layout.move(slots, SOURCES, -1)
        assertEquals(listOf(SOURCES, PLAYBACK), moved.pinned)
        assertEquals(moved, moved.move(slots, SOURCES, -1))
        assertEquals(moved, moved.move(slots, PLAYBACK, 1))
        assertEquals(slots, moved.pin(SOURCES).pin(PLAYBACK).rows(slots))
        assertEquals(slots, SettingsOrder.Default.rows(slots))
    }

    @Test fun hiddenRowsRemainRecoverableAndSearchPreservesOriginalRelevanceOrder() {
        val layout = original.pin(SOURCES).pin(APPEARANCE).hide(APPEARANCE)
        assertFalse(APPEARANCE in layout.rows(slots))
        assertFalse(APPEARANCE in layout.pinned)
        assertEquals(listOf(SOURCES) + (slots - SOURCES), layout.rows(slots, showAll = true))
        val matches = listOf(APPEARANCE, PLAYBACK, SOURCES)
        assertEquals(matches, layout.rows(matches, searching = true))
        assertEquals(original.pin(SOURCES), layout.hide(APPEARANCE))
        assertTrue(APPEARANCE in layout.pin(APPEARANCE).rows(slots))
    }

    @Test fun invalidStoredStateCannotDuplicateOrHideProtectedControls() {
        for (value in listOf(null, "", "v2|||", "v1|playback", "v1|x".repeat(3000))) {
            assertEquals(original, SettingsOrder.decode(value))
        }
        val layout = SettingsOrder.decode(
            "v1|unknown,playback,playback|sources,sources,old|profiles,account,backup,services,sources,appearance",
        )
        assertEquals(listOf(SOURCES), layout.pinned)
        assertEquals(setOf(APPEARANCE), layout.hidden)
        assertEquals(listOf(SOURCES, PLAYBACK, PROFILES, ACCOUNT, SERVICES, BACKUP), layout.rows(slots + slots))
        for (id in listOf(PROFILES, ACCOUNT, PICKER_TOOLS, BACKUP, DEBRID, SERVICES, METADATA)) {
            assertEquals(layout, layout.hide(id))
        }
        assertEquals(layout, SettingsOrder.decode(layout.encode()))
    }

    @Test fun changesInEligibilityDoNotResurrectUnavailableRowsOrLoseSavedPositions() {
        val prior = original.move(slots, PLAYBACK, -1).pin(SERVICES).hide(APPEARANCE)
        val limited = slots - SERVICES - PLAYBACK
        val edited = prior.move(limited, SOURCES, -1)
        assertEquals(listOf(PROFILES, SOURCES, ACCOUNT, BACKUP), edited.rows(limited))
        assertEquals(edited, edited.move(limited, SERVICES, 1))
        assertEquals(edited, edited.move(limited, APPEARANCE, -1))
        assertEquals(edited, edited.move(limited, ACCOUNT, -2))
        assertEquals(listOf(SERVICES, PROFILES, SOURCES, PLAYBACK, ACCOUNT, BACKUP, VIDEO),
            SettingsOrder.decode(edited.encode()).rows(slots + VIDEO))
    }

    @Test fun menuUsesTheLiveRowsAndCallbackExactlyOnceEvenWhenTitlesMatch() {
        val called = mutableListOf<String>()
        val menu = SettingsMenu<() -> Unit>().apply {
            section(LIBRARY, "Library") { called += "library" }
            section(HISTORY, "Library", matches = false) { called += "history" }
            section(PLAYBACK, "Playback") { called += "play" }
        }
        val order = original.pin(PLAYBACK).hide(LIBRARY)
        menu.visible(order).forEach { it.body() }
        assertEquals(listOf("play", "history"), called)
        called.clear()
        menu.visible(order, searching = true).forEach { it.body() }
        assertEquals(listOf("library", "play"), called)
        assertEquals(listOf(LIBRARY, HISTORY, PLAYBACK), menu.ids)
    }

    @Test fun deviceOnlyEditsRefuseAStaleOwnerOrChangedFileAndResetRemovesTheKey() {
        var active = true
        var saved: String? = null
        val session = SettingsOrderSession({ active }, { saved }, { saved = it })
        val pinned = original.pin(PLAYBACK)
        assertTrue(session.save(original, pinned))
        assertEquals(pinned, SettingsOrder.decode(saved))
        active = false
        assertFalse(session.save(pinned, original))
        active = true
        saved = original.pin(SOURCES).encode()
        assertFalse(session.save(pinned, original))
        saved = pinned.encode()
        assertTrue(session.save(pinned, original))
        assertEquals(null, saved)
        session.retire()
        assertFalse(session.save(original, pinned))
        assertEquals(null, saved)
    }

    @Test fun remoteMovementAlwaysRevealsTheNewPositionAndDoesNotStealArrowFocus() {
        val editor = source("ui/settings/SettingsOrderEditor.kt")
        val movement = editor.substringAfter("fun change(").substringBefore("BoxWithConstraints(")
        assertFalse("reveal must also run for ordinary moves", "keyboard && focusPin" in movement)
        assertTrue("keep movement in view", "anchor.bringIntoView()" in movement)
        assertTrue("up arrow has a focus target", ".focusRequester(upFocus)" in editor)
        assertTrue("down arrow has a focus target", ".focusRequester(downFocus)" in editor)
    }

    @Test fun changingLocaleCanMatchAHiddenTitleWithoutReorderingSearchResults() {
        val menu = SettingsMenu<String>("звук").apply {
            section(AUDIO, "Вывод звука", matches = false, body = "audio")
            section(PLAYBACK, "Playback", matches = true, body = "play")
        }
        val layout = original.hide(AUDIO).pin(PLAYBACK)
        assertEquals(listOf(AUDIO, PLAYBACK), menu.visible(layout, searching = true).map { it.slot })
        assertEquals(listOf(PLAYBACK), menu.visible(layout).map { it.slot })
    }

    @Test fun bothRootSurfacesUseTheSharedEditorWithoutChangingAvailabilityOrFocusOwnership() {
        val phone = source("ui/screens/OtherScreens.kt").substringAfter("fun SettingsScreen(")
        val tv = source("ui/tv/TvSettingsScreen.kt")
        for ((surface, host) in listOf(false to phone, true to tv)) {
            assertTrue("editor registration $surface", "rememberSettingsOrder(tv = $surface)" in host)
            assertTrue("editor access", "SettingsOrderControls(" in host)
            assertTrue("same menu renders the result", "menu.visible(" in host)
        }
        assertTrue("if (vortxAccountValue != null)" in phone)
        assertTrue("if (activeProfile?.isKids != true)" in phone)
        assertTrue("if (DownloadManager.CREATE_PATH_WIRED)" in phone)
        assertTrue("Modifier.focusRequester(debridServicesFocusRequester)" in phone)
        assertTrue("if (MpvEngineFactory.isBundled)" in tv)
        assertTrue("searching = trimmedQuery.isNotEmpty()" in tv)
        assertTrue("item(key = section.slot.id)" in tv)
        assertTrue("SettingsSlot.PROFILES" in tv && "settingsListState.scrollToItem(2)" !in tv)
    }

    private fun source(path: String): String {
        val file = "src/main/kotlin/com/vortx/android/$path"
        return listOf(File(file), File("app/$file"), File("android/app/$file")).first(File::isFile).readText()
    }
}
