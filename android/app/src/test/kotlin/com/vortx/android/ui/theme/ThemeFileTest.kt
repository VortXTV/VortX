package com.vortx.android.ui.theme

import java.io.File
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The version 1 theme file on Android phone and TV: the strict reader, the contrast floors with their fixes and notes,
 * the ranges and size caps, the canonical writer and the custom web styles cleaner, replayed against the shared
 * fixture (scripts/fixtures/theme-file-v1.json) that the Apple checks and the web tests replay too.
 */
class ThemeFileTest {
    private val fixture = JSONObject(fixtureFile().readText())

    @Test fun limitsAndKeysMatchTheSharedFile() {
        assertEquals("vortx.theme-file.fixture", fixture.getString("schema"))
        assertEquals(1, fixture.getInt("version"))
        assertEquals(fixture.getString("format"), ThemeFile.FORMAT)
        assertEquals(fixture.getInt("themeVersion"), ThemeFile.VERSION)
        val limits = fixture.getJSONObject("limits")
        assertEquals(limits.getInt("maxFileBytes"), ThemeFile.MAX_FILE_BYTES)
        assertEquals(limits.getInt("maxDepth"), ThemeFile.MAX_DEPTH)
        assertEquals(limits.getInt("maxNameLength"), ThemeFile.MAX_NAME_LENGTH)
        assertEquals(limits.getInt("maxAuthorLength"), ThemeFile.MAX_AUTHOR_LENGTH)
        assertEquals(limits.getInt("maxWebCssBytes"), ThemeFile.MAX_WEB_CSS_BYTES)
        for ((key, range) in listOf("textScale" to ThemeFile.TEXT_SCALE_RANGE, "cornerScale" to ThemeFile.CORNER_SCALE_RANGE)) {
            val want = limits.getJSONObject(key)
            assertEquals(key, ThemeFileRange(want.getDouble("min"), want.getDouble("max"), want.getDouble("default")), range)
        }
        val chrome = limits.getJSONObject("chrome")
        assertEquals(chrome.getJSONArray("values").strings(), ThemeFileChrome.entries.map { it.wire })
        assertEquals(chrome.getString("default"), ThemeFile.DEFAULT_CHROME.wire)
        val depth = limits.getJSONObject("depth")
        assertEquals(depth.getJSONArray("values").strings(), ThemeFileDepth.entries.map { it.wire })
        assertEquals(depth.getString("default"), ThemeFile.DEFAULT_DEPTH.wire)

        assertEquals(fixture.getJSONObject("inks").toStringMap(), ThemeFile.INKS)
        val floors = fixture.getJSONObject("floors")
        assertEquals(floors.getDouble("text"), ThemeFile.TEXT_CONTRAST_FLOOR, 0.0)
        assertEquals(floors.getDouble("ui"), ThemeFile.UI_CONTRAST_FLOOR, 0.0)
        assertEquals(floors.getJSONObject("surfaces").toStringMap(), ThemeFile.SURFACE_TEXT_FLOORS.toMap())
        val ladders = fixture.getJSONObject("ladders")
        assertEquals(ladders.getJSONArray("oled").strings(), ThemeFile.OLED_LADDER)
        assertEquals((0 until ladders.getJSONArray("tintedBrightness").length()).map {
            ladders.getJSONArray("tintedBrightness").getDouble(it)
        }, ThemeFile.TINTED_BRIGHTNESS)
        assertEquals(fixture.getInt("accentBrightMixSteps"), ThemeFile.ACCENT_BRIGHT_MIX_STEPS)
        val keys = fixture.getJSONObject("colorKeys")
        assertEquals(keys.getJSONArray("optional").strings(), ThemeFile.OPTIONAL_COLOR_KEYS)
        assertEquals(keys.getJSONArray("fixed").strings(), ThemeFile.FIXED_COLOR_KEYS)
        assertEquals(fixture.getJSONArray("topLevelKeys").strings(), ThemeFile.TOP_LEVEL_KEYS)
    }

    @Test fun contrastMixingAndTheTintedLadderGiveTheSharedNumbers() {
        fixture.getJSONArray("contrastVectors").objects().forEach { v ->
            val got = ThemeFileColor.contrast(color(v.getString("a")), color(v.getString("b")))
            assertEquals("${v.getString("a")} on ${v.getString("b")}", v.getDouble("ratio"), got, 0.0001)
        }
        fixture.getJSONArray("mixVectors").objects().forEach { v ->
            val got = ThemeFileColor.mix(color(v.getString("color")), v.getString("toward") == "white", v.getInt("steps"))
            assertEquals("${v.getString("color")} toward ${v.getString("toward")}", v.getString("result"), ThemeFileColor.hex(got))
        }
        fixture.getJSONArray("tintVectors").objects().forEach { v ->
            val got = ThemeFileColor.tintedDark(color(v.getString("accent")), v.getDouble("brightness"))
            assertEquals("${v.getString("accent")} at ${v.getDouble("brightness")}", v.getString("result"), ThemeFileColor.hex(got))
        }
    }

    @Test fun everyBuiltInAccentPassesWithNoNotesOnBothBackgrounds() {
        fixture.getJSONArray("builtInAccents").objects().forEach { accent ->
            ThemeFileChrome.entries.forEach { chrome ->
                val input = JSONObject().put("format", ThemeFile.FORMAT).put("version", 1).put("name", accent.getString("id"))
                    .put("chrome", chrome.wire)
                    .put("colors", JSONObject().put("accent", accent.getString("base")).put("accentBright", accent.getString("bright")))
                val result = ThemeFile.validate(input.toString())
                val label = "${accent.getString("id")} on ${chrome.wire}"
                assertTrue(label, result is ThemeFileResult.Accepted)
                result as ThemeFileResult.Accepted
                assertEquals(label, emptyList<ThemeFileNote>(), result.notes)
                assertEquals(label, accent.getString("base"), result.theme.colors.accent)
                assertEquals(label, accent.getString("bright"), result.theme.colors.accentBright)
            }
        }
    }

    @Test fun everyThemeCaseReadsCorrectsAndNotesAsTheSharedFileSays() {
        for (case in fixture.getJSONArray("cases").objects()) {
            val name = case.getString("name")
            val expect = case.getJSONObject("expect")
            val result = read(case)
            if (expect.has("refused")) {
                assertEquals(name, ThemeFileResult.Refused(refusal(expect.getString("refused"))), result)
                continue
            }
            assertTrue("$name: accepted, got $result", result is ThemeFileResult.Accepted)
            result as ThemeFileResult.Accepted
            val want = expect.getJSONObject("theme")
            var theme = result.theme
            if (expect.has("webCssLength")) {
                assertEquals("$name: web styles length", expect.getInt("webCssLength"), theme.webCss?.length)
                theme = theme.copy(webCss = null)
            }
            assertEquals(name, expectedTheme(want), theme)
            assertEquals("$name: notes", notes(expect.getJSONArray("notes")), result.notes)
            if (expect.has("canonical")) assertEquals("$name: canonical", expect.getString("canonical"), ThemeFile.encode(result.theme))
            // Written out by VortX and read again, a theme stays under the file cap, is unchanged and has nothing to say.
            val written = ThemeFile.encode(result.theme)
            val writtenBytes = written.toByteArray(Charsets.UTF_8).size
            assertTrue("$name: written out within the file cap", writtenBytes <= ThemeFile.MAX_FILE_BYTES)
            assertEquals("$name: reads back unchanged", ThemeFileResult.Accepted(result.theme, emptyList()),
                ThemeFile.validate(written))
        }
    }

    @Test fun theWebStylesCleanerMatchesTheSharedFile() {
        val css = fixture.getJSONObject("css")
        assertEquals(css.getJSONArray("allowedAtRules").strings(), ThemeCss.ALLOWED_AT_RULES)
        assertEquals(css.getJSONArray("allowedFunctions").strings(), ThemeCss.ALLOWED_FUNCTIONS)
        assertEquals(css.getJSONArray("allowedDataImages").strings(), ThemeCss.ALLOWED_DATA_IMAGES)
        assertEquals(css.getJSONArray("noteOrder").strings(), ThemeCss.NOTE_ORDER)
        for (case in css.getJSONArray("cases").objects()) {
            val name = case.getString("name")
            val result = ThemeCss.sanitize(case.getString("input"))
            assertEquals(name, case.getString("output"), result.css)
            assertEquals("$name: notes", case.getJSONArray("notes").strings(), result.notes)
            assertEquals("$name: cleaning twice changes nothing", result.css, ThemeCss.sanitize(result.css).css)
        }
    }

    private fun read(case: JSONObject): ThemeFileResult {
        if (case.has("textBase64")) return ThemeFile.validate(Base64.getDecoder().decode(case.getString("textBase64")))
        if (case.has("text")) return ThemeFile.validate(case.getString("text"))
        val input = JSONObject(case.getJSONObject("input").toString())
        if (case.has("pad")) {
            val pad = case.getJSONObject("pad")
            val run = pad.getString("char").repeat(pad.getInt("count"))
            input.put(pad.getString("key"), pad.optString("before") + run + pad.optString("after"))
        }
        return ThemeFile.validate(input.toString())
    }

    private fun expectedTheme(want: JSONObject): ThemeFileTheme {
        val c = want.getJSONObject("colors")
        return ThemeFileTheme(
            name = want.getString("name"),
            author = if (want.has("author")) want.getString("author") else null,
            chrome = ThemeFileChrome.entries.first { it.wire == want.getString("chrome") },
            colors = ThemeFileColors(
                accent = c.getString("accent"), accentBright = c.getString("accentBright"), onAccent = c.getString("onAccent"),
                canvas = c.getString("canvas"), surface1 = c.getString("surface1"), surface2 = c.getString("surface2"),
                surface3 = c.getString("surface3"), hairline = c.getString("hairline"), focusRing = c.getString("focusRing"),
                playerAccent = c.getString("playerAccent"),
            ),
            textScale = want.getDouble("textScale"),
            cornerScale = want.getDouble("cornerScale"),
            depth = ThemeFileDepth.entries.first { it.wire == want.getString("depth") },
            webCss = if (want.has("webCss")) want.getString("webCss") else null,
        )
    }

    private fun notes(raw: JSONArray): List<ThemeFileNote> = raw.objects().map {
        ThemeFileNote(it.getString("code"), if (it.isNull("field")) null else it.getString("field"))
    }

    private fun refusal(wire: String) = ThemeFileRefusal.entries.first { it.wire == wire }
    private fun color(hex: String) = requireNotNull(ThemeFileColor.parse(hex)) { hex }

    companion object {
        fun fixtureFile(): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/fixtures/theme-file-v1.json") }
                .firstOrNull(File::isFile) ?: error("The shared theme file fixture is unavailable")
        }

        fun JSONArray.strings(): List<String> = (0 until length()).map(::getString)
        fun JSONArray.objects(): List<JSONObject> = (0 until length()).map(::getJSONObject)
        fun JSONObject.toStringMap(): Map<String, String> = keys().asSequence().associateWith(::getString)
    }
}
