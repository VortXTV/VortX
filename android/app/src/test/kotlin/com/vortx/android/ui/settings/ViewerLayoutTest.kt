package com.vortx.android.ui.settings

import com.vortx.android.ui.settings.SettingsSlot.*
import org.junit.Assert.*
import org.junit.Test

class ViewerLayoutTest {
    @Test fun simpleViewUsesOnlyPermittedRowsAndKeepsManualPinsOrderAndHides() {
        val menu = SettingsMenu<String>().apply {
            for (slot in listOf(PROFILES, APPEARANCE, ADDONS, PLAYBACK, SERVERS, DEBRID, BACKUP, GALLERY)) {
                section(slot, slot.id, matches = slot in setOf(SERVERS, PLAYBACK), body = slot.id)
            }
        }
        val saved = SettingsOrder.Default.pin(GALLERY).hide(PLAYBACK).move(menu.ids, ADDONS, -1)
        val original = saved.encode()
        assertEquals(listOf(GALLERY, PROFILES, ADDONS, APPEARANCE, BACKUP),
            menu.visible(saved, simple = true).map { it.slot })
        assertEquals(saved.rows(menu.ids), menu.visible(saved).map { it.slot })
        val preview = menu.visible(saved, showAll = true, simple = true)
        assertEquals(saved.rows(menu.ids, showAll = true), preview.map { it.slot })
        assertEquals(menu.ids.toSet(), preview.map { it.slot }.toSet())
        assertFalse(preview.any { it.slot == ACCOUNT || it.slot == DOWNLOADS })
        assertEquals(listOf(PLAYBACK, SERVERS), menu.visible(saved, searching = true, simple = true).map { it.slot })
        assertEquals(original, saved.encode())
    }

    @Test fun allSettingsAndExitAreAvailableEvenWithNoEligibleEssentials() {
        val menu = SettingsMenu<Int>().apply { section(AUDIO, "Sound", body = 1) }
        val order = SettingsOrder.Default.hide(AUDIO)
        val view = ViewerLayout(simple = true)
        assertTrue(menu.visible(order, simple = view.simple).isEmpty())
        assertEquals(listOf(1), menu.visible(order, showAll = true, simple = view.simple).map { it.body })
        assertFalse(view.copy(simple = false).simple)
        assertTrue(menu.visible(order, simple = false).isEmpty())
    }

    @Test fun togglingSimpleViewNeverChangesDisplayChoicesOrEntitlements() {
        for (background in ViewerBackground.entries) for (face in ViewerTypeface.entries)
            for (bar in ViewerNavigation.entries) for (flag in listOf(false, true)) {
                val original = ViewerLayout(false, background, face, flag, bar, !flag, flag)
                val enabled = ViewerLayout.decode(original.copy(simple = true).encode())
                assertTrue(enabled.simple)
                assertEquals(original, enabled.copy(simple = false))
                assertEquals(original, ViewerLayout.decode(original.encode()))
            }
    }

    @Test fun malformedOrUnknownRecordsKeepTheStandardView() {
        for (raw in listOf(null, "", "v1", "v2|1|DUSK|SERIF|1|TOP|1|1", "v1|1|DUSK|SERIF|1|TOP|1|1|x",
            "v1|1|DUSK|SERIF|on|TOP|1|1", "v1|1|DUSK|unknown|1|TOP|1|1", "x".repeat(512))) {
            assertEquals(ViewerLayout(), ViewerLayout.decode(raw))
        }
        assertFalse(ViewerLayout().simple)
        assertEquals(ViewerBackground.OFF, ViewerLayout().background)
        assertFalse(ViewerLayout().topOnTv)
        assertFalse(ViewerLayout().extraTvInsets)
    }

    @Test fun splitAndFoldedWidthsAdaptWithoutChangingThePreferenceOrReducingText() {
        val top = ViewerLayout(navigation = ViewerNavigation.TOP, comfortable = true)
        assertTrue(top.useTopBar(420f, 1f))
        assertFalse(top.useTopBar(305f, 1f))
        assertFalse(top.useTopBar(365f, 2.5f))
        assertFalse(top.useTopBar(Float.NaN, 1f))
        assertFalse(top.useTopBar(Float.POSITIVE_INFINITY, 1f))
        assertTrue(top.useTopBar(900f, 2.5f))
        assertFalse(top.copy(navigation = ViewerNavigation.BOTTOM).useTopBar(1200f, 1f))
        assertFalse(ViewerLayout().useTopBar(759f, 1f))
        assertTrue(ViewerLayout().useTopBar(760f, 1f))
        assertEquals(ViewerNavigation.TOP, top.navigation)
        assertTrue(top.textMultiplier > 1f)
        assertEquals(1f, ViewerLayout().textMultiplier)
    }

    @Test fun gradientsAreLocalAndYieldToOledContrastAndOpaqueSurfaces() {
        for (background in ViewerBackground.entries) {
            val layout = ViewerLayout(background = background)
            assertEquals(background, layout.effectiveBackground(oled = false, opaque = false))
            assertEquals(ViewerBackground.OFF, layout.effectiveBackground(oled = true, opaque = false))
            assertEquals(ViewerBackground.OFF, layout.effectiveBackground(oled = false, opaque = true))
            assertEquals(ViewerBackground.OFF, layout.effectiveBackground(oled = false, opaque = false, customPalette = true))
            assertEquals(background, layout.background)
        }
    }

    @Test fun switchingViewerSigningOutAndRetiringCloseOldActionsIncludingSameViewerReturn() {
        val file = mutableMapOf<String, String>()
        var visit = 1
        fun mount(key: String, whenOpened: Int = visit) =
            ViewerLayoutSession({ visit == whenOpened }, { file[key] }, { raw ->
                if (raw == null) file.remove(key) else file[key] = raw
            })
        val first = mount("viewer-a")
        val simple = ViewerLayout(simple = true, extraTvInsets = true)
        assertTrue(first.save(ViewerLayout(), simple))
        visit++
        val other = mount("viewer-b")
        assertEquals(ViewerLayout(), other.read())
        assertEquals(null, first.read())
        assertFalse(first.save(simple, ViewerLayout()))
        visit++
        assertEquals(ViewerLayout(), mount("signed-out").read())
        val again = mount("viewer-a")
        assertEquals(simple, again.read())
        assertFalse(first.save(simple, ViewerLayout()))
        assertTrue(again.save(simple, ViewerLayout()))
        assertTrue(file.isEmpty())
        again.retire()
        assertFalse(again.save(ViewerLayout(), simple))
        assertNull(again.read())
    }

    @Test fun stalePreviewCannotOverwriteANewerChoiceAndUnavailableViewersNeverRead() {
        var raw: String? = null
        val mounted = ViewerLayoutSession({ true }, { raw }, { raw = it })
        val before = checkNotNull(mounted.read())
        raw = before.copy(background = ViewerBackground.OCEAN).encode()
        assertFalse(mounted.save(before, before.copy(simple = true)))
        assertEquals(ViewerBackground.OCEAN, mounted.read()?.background)
        val unavailable = ViewerLayoutSession({ false }, { error("unavailable read") }, { error("unavailable write") })
        assertNull(unavailable.read())
        assertFalse(unavailable.save(before, before.copy(simple = true)))
    }
}
