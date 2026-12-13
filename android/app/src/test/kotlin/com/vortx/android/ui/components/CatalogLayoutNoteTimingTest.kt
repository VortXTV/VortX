package com.vortx.android.ui.components

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** When the one-time catalog layout note may show on phone and TV Home. */
class CatalogLayoutNoteTimingTest {
    @Test fun `TV opens the note only as Home first shows rows on a visit`() {
        // Nothing is settled while Home is still loading.
        assertNull(CatalogLayoutNoteTiming.tvArrival(decided = null, homeShown = false, pending = true))
        // Home's first rows already hide catalogs: the note opens before the viewer starts moving.
        assertEquals(true, CatalogLayoutNoteTiming.tvArrival(decided = null, homeShown = true, pending = true))
        // Home's first rows hid nothing: this visit is settled without a note.
        assertEquals(false, CatalogLayoutNoteTiming.tvArrival(decided = null, homeShown = true, pending = false))
        // A note that turns up later, while the viewer browses, waits for the next visit.
        assertEquals(false, CatalogLayoutNoteTiming.tvArrival(decided = false, homeShown = true, pending = true))
        // Once opened, the visit's decision stands until the viewer dismisses the note.
        assertEquals(true, CatalogLayoutNoteTiming.tvArrival(decided = true, homeShown = true, pending = false))
    }

    @Test fun `phone scrolls a late note into view only for a viewer still at the top`() {
        // The note sat first from the start.
        assertTrue(CatalogLayoutNoteTiming.revealOnPhone(firstVisibleItemIndex = 0))
        // The note arrived above the row that was on top, so the list now starts one row in.
        assertTrue(CatalogLayoutNoteTiming.revealOnPhone(firstVisibleItemIndex = 1))
        // A viewer further down keeps their place; the note waits at the top of Home.
        assertFalse(CatalogLayoutNoteTiming.revealOnPhone(firstVisibleItemIndex = 2))
        assertFalse(CatalogLayoutNoteTiming.revealOnPhone(firstVisibleItemIndex = 9))
    }
}
