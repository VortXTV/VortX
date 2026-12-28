package com.vortx.android.ui.settings

import com.vortx.android.ui.settings.SetupGroup.*
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class PortableSetupTest {
    private val all = SetupGroup.entries.toSet()
    private val stock = ViewerLayout()
    private val saved = ViewerLayout(true, ViewerBackground.DUSK, ViewerTypeface.SANS, true, ViewerNavigation.AUTO, false, true)

    private fun fixture(name: String) = File("../../test-fixtures/portable-setup/$name.txt").readText()

    @Test fun exportIsSelectedScopedAndReplaysTheOtherPlatforms() {
        val setup = PortableSetup.from(saved, tv = true)
        assertEquals(fixture("android").trim(), setup.code(all))
        assertEquals("VX1-G1-S1", setup.code(setOf(GRADIENT, SIMPLE)))
        assertNull(setup.code(emptySet()))
        assertEquals("VX1-G1-F3-C1-S1-N2", PortableSetup.from(saved, tv = false).code(all))
        val web = checkNotNull(PortableSetup.parse(fixture("web")))
        val apple = checkNotNull(PortableSetup.parse(fixture("apple")))
        assertEquals(setOf(MARGIN), web.skipped(tv = false))
        assertEquals(setOf(NAVIGATION), web.skipped(tv = true))
        assertEquals(setOf(FONT), apple.skipped(tv = true))
        assertEquals(saved, apple.applying(emptySet(), saved, tv = true))
        assertEquals(saved.copy(topOnTv = true, background = ViewerBackground.OCEAN), apple.applying(all, saved, tv = true))
        assertEquals(saved.copy(typeface = ViewerTypeface.SERIF, simple = false),
            web.applying(setOf(FONT, SIMPLE), saved, tv = false))
        assertEquals(stock, PortableSetup.from(stock, tv = true).applying(all, saved, tv = true))
        assertEquals("VX1-N2", PortableSetup.parse("vx1-n2\r\n")?.code(all))
    }

    @Test fun malformedAndUnexpectedFieldsFailClosed() {
        for (bad in fixture("invalid").lines() + listOf("VX1-S1\u0000", "VX1-C1\nVX1-F2", " ".repeat(33) + "VX1-G1")) {
            assertNull(bad, PortableSetup.parse(bad))
        }
    }

    @Test fun staleSelectionAndConcurrentEditsCannotApplyOrUndoAnotherView() {
        var raw: String? = saved.encode()
        var active = true
        val visit = ViewerLayoutSession({ active }, { raw }, { raw = it })
        val imported = checkNotNull(PortableSetup.parse(fixture("apple"))).applying(all, saved, tv = true)
        assertTrue(visit.save(saved, imported))
        active = false
        assertFalse(visit.save(imported, saved))
        assertNull(visit.read())
        active = true
        assertTrue(visit.save(imported, saved))
        assertFalse(visit.save(imported, stock))
        visit.retire()
        assertFalse(visit.save(saved, imported))
        assertEquals(saved.encode(), raw)
    }
}
