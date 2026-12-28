package com.vortx.android.whatsnew

import androidx.compose.ui.input.key.Key
import com.vortx.android.update.scrollUpdateNotes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class UpdateNoteScrollTest {
    @Test
    fun remoteAndKeyboardScrollLongNotesAndReturnFocusAtBothEdges() {
        var position = 0f
        fun press(key: Key) = scrollUpdateNotes(key, viewport = 100) { delta ->
            val before = position
            position = (position + delta).coerceIn(0f, 125f)
            position - before
        }
        assertFalse(press(Key.DirectionUp))
        assertTrue(press(Key.DirectionDown))
        assertTrue(position > 0f && position < 100f)
        assertTrue(press(Key.PageDown))
        assertEquals(125f, position)
        assertFalse(press(Key.DirectionDown))
        assertFalse(press(Key.Enter))
        assertFalse(press(Key.Back))
        assertEquals(125f, position)
        assertTrue(press(Key.PageUp))
        assertTrue(press(Key.DirectionUp))
        assertEquals(0f, position)
        assertFalse(press(Key.PageUp))
    }
}
