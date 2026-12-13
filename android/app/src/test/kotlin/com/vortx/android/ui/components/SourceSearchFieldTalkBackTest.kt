package com.vortx.android.ui.components

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * TalkBack reads an editable field's content description in place of the text typed into it, so the source
 * search field carries no content description. Its name is a visible label ("Search sources", the same name the
 * Apple field gives VoiceOver), and the short example words are a placeholder that shows only while the field is
 * empty, so whatever the viewer typed is what TalkBack reads back. The Clear search icon keeps its own name and the
 * search glass stays decorative. A source-text contract: Compose UI tests here run only on a device.
 */
class SourceSearchFieldTalkBackTest {
    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()

    private val field = read("src/main/kotlin/com/vortx/android/ui/components/SourceSearchField.kt")
    private val strings = read("src/main/res/values/strings_source_search.xml")

    private fun string(name: String): String? =
        Regex("""<string name="$name">([^<]*)</string>""").find(strings)?.groupValues?.get(1)

    @Test fun `the editable field has no content description, so TalkBack reads the typed text`() {
        assertFalse("no semantics override on the editable field", field.contains(".semantics"))
        assertFalse(field.contains("import androidx.compose.ui.semantics.contentDescription"))
        val textField = field.substring(field.indexOf("OutlinedTextField("))
        val overrides = Regex("""contentDescription\s*=\s*([^,\n]+)""").findAll(textField).map { it.groupValues[1].trim() }.toList()
        assertEquals("only the decorative glass and the Clear search button name themselves",
            listOf("null", "stringResource(R.string.source_search_clear)"), overrides)
    }

    @Test fun `the field is named by a visible label and hints with a short placeholder`() {
        assertTrue(field.contains("label = { Text(stringResource(R.string.source_search_placeholder)"))
        assertTrue(field.contains("placeholder = { Text(stringResource(R.string.source_search_hint)"))
        assertEquals("Search sources", string("source_search_placeholder"))
        val hint = checkNotNull(string("source_search_hint"))
        assertTrue("the hint is a few example words, not a paragraph: $hint", hint.length <= 48 && !hint.contains(". "))
        assertTrue(field.contains("maxLines = 1, overflow = TextOverflow.Ellipsis"))
    }

    @Test fun `the long spoken description is gone from the strings`() {
        assertEquals(null, string("source_search_description"))
        listOf('\u2014', '\u2013').forEach { dash -> assertFalse("no em or en dashes in the strings", strings.contains(dash)) }
    }
}
