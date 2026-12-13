package com.vortx.android.player

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The rows the line picker sheet draws for a search (design S3): which lines it lists, which one it marks and
 * focuses, where that row sits in the list, and whether it says that nothing matches. The sheet draws exactly
 * these, so the search's behaviour on phones and TVs is checked here rather than by reading the sheet's source.
 */
class SubtitleLinePickerRowsTest {
    private val picker = SubtitleLinePickerUi(
        waiting = false,
        lines = listOf(
            SubtitleLinePickerUi.Line(40, 60_000, "Where are you going?"),
            SubtitleLinePickerUi.Line(41, 62_000, "Don’t go to the CAFÉ."),
            SubtitleLinePickerUi.Line(42, 64_000, "Fine."),
            SubtitleLinePickerUi.Line(43, 66_000, "Go on then."),
            SubtitleLinePickerUi.Line(44, 68_000, "Stay here."),
        ),
        focusIndex = 44,
    )

    private fun SubtitleLinePickerRows.indices() = shown.map(SubtitleLinePickerUi.Line::index)

    @Test fun withNoSearchEveryLineIsListedAndTheViewersLineIsFocused() {
        val rows = picker.rows(query = "", selected = 44)
        assertEquals(listOf(40, 41, 42, 43, 44), rows.indices())
        assertEquals(44, rows.focus)
        assertEquals("the focused row's place in the list", 4, rows.focusPosition)
        assertFalse(rows.findsNothing)
        assertEquals("a query with no letter or number is no search", picker.lines, picker.rows(" ?! ", 44).shown)
    }

    @Test fun aSearchListsOnlyItsMatchesAndFocusesTheOneNearestTheViewersLine() {
        val rows = picker.rows(query = "GO", selected = 44)
        assertEquals("case and punctuation are ignored", listOf(40, 41, 43), rows.indices())
        assertEquals("the match nearest the viewer's line", 43, rows.focus)
        assertEquals(2, rows.focusPosition)
        assertEquals("the rows keep their own times and words", picker.lines[3], rows.shown[2])
        assertEquals("accents and apostrophes are ignored", listOf(41), picker.rows("dont go to the cafe", 44).indices())
    }

    @Test fun theViewersLineStaysFocusedWhileTheSearchListsIt() {
        val rows = picker.rows(query = "go", selected = 41)
        assertEquals(41, rows.focus)
        assertEquals(1, rows.focusPosition)
        assertEquals("clearing the search returns to that line", 41, picker.rows("", 41).focus)
        assertEquals(1, picker.rows("", 41).focusPosition)
    }

    @Test fun aSearchWithNoMatchListsNothingAndSaysSo() {
        val rows = picker.rows(query = "nobody", selected = 44)
        assertTrue(rows.shown.isEmpty())
        assertNull(rows.focus)
        assertEquals(0, rows.focusPosition)
        assertTrue(rows.findsNothing)
    }

    @Test fun aFocusOutsideTheListFallsBackToItsFirstRow() {
        val rows = picker.rows(query = "", selected = 7)
        assertEquals(7, rows.focus)
        assertEquals("no row holds it, so the first row takes focus", 0, rows.focusPosition)
        assertFalse(SubtitleLinePickerUi(waiting = true).rows("go", null).findsNothing)
    }
}
