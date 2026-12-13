package com.vortx.android.ui.theme

import com.vortx.android.R
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The theme file words on Android phone and TV match Apple and the web exactly: every refusal, note and setting name
 * in the shared fixture's copy is its string resource in res/values/strings_theme_file.xml, and every refusal, note
 * and field the validator can produce has its own resource.
 */
class ThemeFileCopyTest {
    private val copy = JSONObject(ThemeFileTest.fixtureFile().readText()).getJSONObject("copy")
    private val resources = Regex("""<string name="(theme_file_[a-z0-9_]+)"[^>]*>(.*?)</string>""", RegexOption.DOT_MATCHES_ALL)
        .findAll(source("src/main/res/values/strings_theme_file.xml"))
        .associate { it.groupValues[1] to unescape(it.groupValues[2]) }

    @Test fun everyRefusalNoteAndFieldIsItsExactStringResource() {
        val expected = mutableMapOf<String, String>()
        val refusals = copy.getJSONObject("refusals")
        refusals.keys().forEach { expected["theme_file_refusal_" + snake(it)] = refusals.getString(it) }
        val notes = copy.getJSONObject("notes")
        notes.keys().forEach { expected["theme_file_note_" + snake(it)] = notes.getString(it).replace("{field}", "%1\$s") }
        val fields = copy.getJSONObject("fields")
        fields.keys().forEach { expected["theme_file_field_" + snake(it)] = fields.getString(it) }
        assertEquals(expected, resources)
        resources.values.forEach { assertFalse("no long dashes: $it", it.contains('\u2014') || it.contains('\u2013')) }
        assertEquals(copy.getString("untitledName"), ThemeFile.UNTITLED_NAME)
    }

    @Test fun everyRefusalNoteAndFieldPointsAtItsOwnResource() {
        ThemeFileRefusal.entries.forEach {
            assertEquals(it.wire, stringId("theme_file_refusal_" + snake(it.wire)), ThemeFileCopy.refusal(it))
        }
        copy.getJSONObject("notes").keys().forEach { code ->
            assertEquals(code, stringId("theme_file_note_" + snake(code)), ThemeFileCopy.note(code))
        }
        copy.getJSONObject("fields").keys().forEach { field ->
            assertEquals(field, stringId("theme_file_field_" + snake(field)), ThemeFileCopy.field(field))
        }
        assertEquals("an unknown note has no words", null, ThemeFileCopy.note("somethingElse"))
        // Every field a note can name has a label: the optional colours, the accent and the top level settings.
        (ThemeFile.OPTIONAL_COLOR_KEYS + listOf("accent", "author", "chrome", "depth", "textScale", "cornerScale", "webCss"))
            .forEach { assertTrue("label for $it", ThemeFileCopy.field(it) != null) }
    }

    private fun snake(key: String) = key.replace(Regex("([A-Z0-9]+)")) { "_" + it.value.lowercase() }
    private fun stringId(name: String): Int = R.string::class.java.getField(name).getInt(null)
    private fun unescape(raw: String) = raw.trim().replace("\\'", "'").replace("\\\"", "\"").replace("&amp;", "&").replace("&lt;", "<")

    private fun source(relative: String): String {
        val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
        return generateSequence(start) { it.parentFile }
            .flatMap { sequenceOf(File(it, relative), File(it, "android/app/$relative"), File(it, "app/$relative")) }
            .firstOrNull(File::isFile)?.readText() ?: error("$relative is unavailable")
    }
}
