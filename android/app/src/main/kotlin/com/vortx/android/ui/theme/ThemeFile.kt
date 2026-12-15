package com.vortx.android.ui.theme

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.util.Locale
import kotlin.math.floor

/** Background style of a theme: the accent tinted near black the apps use today, or true black for OLED screens. */
enum class ThemeFileChrome(val wire: String) { Tinted("tinted"), Oled("oled") }

/** How much shadow and lift raised surfaces get. */
enum class ThemeFileDepth(val wire: String) { Flat("flat"), Standard("standard"), Deep("deep") }

enum class ThemeFileRefusal(val wire: String) {
    TooLarge("tooLarge"), Unreadable("unreadable"), NewerVersion("newerVersion"), NoAccent("noAccent"),
}

data class ThemeFileColors(
    val accent: String,
    val accentBright: String,
    /** The ink on the accent, always worked out by VortX. */
    val onAccent: String,
    val canvas: String,
    val surface1: String,
    val surface2: String,
    val surface3: String,
    val hairline: String,
    val focusRing: String,
    val playerAccent: String,
)

/** A theme after reading: every value in range, every colour `#RRGGBB`, the contrast floors met. */
data class ThemeFileTheme(
    val name: String,
    val author: String?,
    val chrome: ThemeFileChrome,
    val colors: ThemeFileColors,
    val textScale: Double,
    val cornerScale: Double,
    val depth: ThemeFileDepth,
    /** Custom web styles, already cleaned. Only the web, the desktop app and the LG and Samsung builds apply them. */
    val webCss: String?,
)

/** Something VortX changed or left out while reading a theme. [field] names the setting when the note is about one. */
data class ThemeFileNote(val code: String, val field: String?)

sealed interface ThemeFileResult {
    data class Accepted(val theme: ThemeFileTheme, val notes: List<ThemeFileNote>) : ThemeFileResult
    data class Refused(val refusal: ThemeFileRefusal) : ThemeFileResult
}

data class ThemeFileRange(val min: Double, val max: Double, val defaultValue: Double)

/**
 * Version 1 theme files: read one, keep it within the ranges and size caps, make sure text and controls stay easy to
 * read (the contrast floors, fixed automatically with a note), clean its custom web styles, and write it back out in
 * one canonical form. Groundwork only: nothing here applies a theme yet.
 *
 * The Apple (ThemeFile.swift) and web (themeFile.ts) twins follow these rules step for step, and all three replay
 * scripts/fixtures/theme-file-v1.json (ThemeFileTest here), so a theme reads, corrects and writes out the same way on
 * every device.
 *
 * A theme can set the accent, its glow, the four surfaces and the dividers, the focus ring, the player accent, true
 * black or tinted backgrounds, text size, corner rounding, depth and (web surfaces only) custom web styles. It can't
 * set text colours, the warning and status colours, fonts, imagery, the X mark or layout.
 */
object ThemeFile {
    const val FORMAT = "vortx-theme"
    const val VERSION = 1

    const val MAX_FILE_BYTES = 65536
    const val MAX_DEPTH = 16
    const val MAX_NAME_LENGTH = 40
    const val MAX_AUTHOR_LENGTH = 40
    const val MAX_WEB_CSS_BYTES = 16384

    /** The name a theme gets when its file has none. Part of the theme itself, so the same words on every device. */
    const val UNTITLED_NAME = "Untitled theme"

    /** The same range as the Text size setting. */
    val TEXT_SCALE_RANGE = ThemeFileRange(0.80, 1.40, 1.0)
    val CORNER_SCALE_RANGE = ThemeFileRange(0.50, 1.50, 1.0)
    val DEFAULT_CHROME = ThemeFileChrome.Tinted
    val DEFAULT_DEPTH = ThemeFileDepth.Standard

    /** VortX's own colours a theme is checked against: the text tiers, the two inks for the accent, and the player glass. */
    val INKS = mapOf(
        "textPrimary" to "#F6F1E9", "textSecondary" to "#BCB1A1", "textTertiary" to "#9E9485",
        "inkDark" to "#1A1A1C", "inkLight" to "#F7F7F5", "playerScrim" to "#141110",
    )
    /** WCAG floors: 4.5 to 1 for text, 3 to 1 for controls (focus, progress, accents). */
    const val TEXT_CONTRAST_FLOOR = 4.5
    const val UI_CONTRAST_FLOOR = 3.0
    /** The faintest text each surface carries. */
    val SURFACE_TEXT_FLOORS = listOf(
        "canvas" to "textTertiary", "surface1" to "textTertiary", "surface2" to "textSecondary", "surface3" to "textSecondary",
    )
    val OLED_LADDER = listOf("#000000", "#0E0E0F", "#181819", "#242426", "#323234")
    val TINTED_BRIGHTNESS = listOf(0.085, 0.130, 0.175, 0.225, 0.260)
    const val ACCENT_BRIGHT_MIX_STEPS = 15

    val OPTIONAL_COLOR_KEYS = listOf("accentBright", "canvas", "surface1", "surface2", "surface3", "hairline", "focusRing", "playerAccent")
    val FIXED_COLOR_KEYS = listOf("textPrimary", "textSecondary", "textTertiary", "danger", "ok", "warn")
    val TOP_LEVEL_KEYS = listOf("format", "version", "name", "author", "chrome", "colors", "textScale", "cornerScale", "depth", "webCss")
    private val SURFACE_KEYS = listOf("canvas", "surface1", "surface2", "surface3", "hairline")
    private val BLACK = ThemeFileRgb(0, 0, 0)

    // Reading

    /** Read a theme file's bytes, refusing ones that aren't UTF-8. Never throws. */
    fun validate(bytes: ByteArray): ThemeFileResult {
        if (bytes.size > MAX_FILE_BYTES) return ThemeFileResult.Refused(ThemeFileRefusal.TooLarge)
        val text = try {
            Charsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes)).toString()
        } catch (_: CharacterCodingException) {
            return ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
        }
        return validate(text)
    }

    /** Read a theme file's text. Never throws: a file VortX can't use comes back refused with the reason. */
    fun validate(text: String): ThemeFileResult {
        if (utf8Length(text) > MAX_FILE_BYTES) return ThemeFileResult.Refused(ThemeFileRefusal.TooLarge)
        val root = ThemeFileJson.read(text, MAX_DEPTH) as? ThemeFileJson.Value.Object
            ?: return ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
        return read(root.fields)
    }

    private fun read(root: Map<String, ThemeFileJson.Value>): ThemeFileResult {
        if (root["format"] != ThemeFileJson.Value.Text(FORMAT)) return ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
        val version = (root["version"] as? ThemeFileJson.Value.Number)?.value
        if (version == null || floor(version) != version || version < 1) return ThemeFileResult.Refused(ThemeFileRefusal.Unreadable)
        if (version > VERSION) return ThemeFileResult.Refused(ThemeFileRefusal.NewerVersion)
        val colors = (root["colors"] as? ThemeFileJson.Value.Object)?.fields
        val accent = (colors?.get("accent") as? ThemeFileJson.Value.Text)?.let { ThemeFileColor.parse(it.value) }
        if (colors == null || accent == null) return ThemeFileResult.Refused(ThemeFileRefusal.NoAccent)

        val notes = Notes()
        val name = readName(root, notes)
        val author = readAuthor(root, notes)
        val chrome = readChoice(root, "chrome", ThemeFileChrome.entries.associateBy { it.wire }, DEFAULT_CHROME, notes)
        var unused = false
        var fixed = false
        for (key in colors.keys) {
            if (key == "accent" || key == "onAccent" || key in OPTIONAL_COLOR_KEYS) continue
            if (key in FIXED_COLOR_KEYS) fixed = true else unused = true
        }
        if (fixed) notes.add("fixedColors")
        val palette = readColors(colors, accent, chrome, notes)
        val textScale = readRange(root, "textScale", TEXT_SCALE_RANGE, notes)
        val cornerScale = readRange(root, "cornerScale", CORNER_SCALE_RANGE, notes)
        val depth = readChoice(root, "depth", ThemeFileDepth.entries.associateBy { it.wire }, DEFAULT_DEPTH, notes)
        val webCss = readWebCss(root, notes)
        if (root.keys.any { it !in TOP_LEVEL_KEYS }) unused = true
        if (unused) notes.add("notUsed")

        val theme = ThemeFileTheme(name, author, chrome, palette, textScale, cornerScale, depth, webCss)
        return ThemeFileResult.Accepted(theme, notes.list)
    }

    private class Notes {
        val list = mutableListOf<ThemeFileNote>()
        fun add(code: String, field: String? = null) {
            val note = ThemeFileNote(code, field)
            if (note !in list) list += note
        }
    }

    /** UTF-8 length the way a browser counts it: a lone surrogate counts as the three bytes of U+FFFD. */
    private fun utf8Length(text: String): Int {
        var bytes = 0
        var i = 0
        while (i < text.length) {
            val c = text[i]
            when {
                c.code < 0x80 -> bytes += 1
                c.code < 0x800 -> bytes += 2
                c.isHighSurrogate() && i + 1 < text.length && text[i + 1].isLowSurrogate() -> { bytes += 4; i++ }
                else -> bytes += 3
            }
            i++
        }
        return bytes
    }

    /** Control characters become spaces, runs of spaces become one, and spaces at the ends go. */
    private fun cleanText(text: String): String {
        val out = StringBuilder()
        var lastWasSpace = true
        var i = 0
        while (i < text.length) {
            val point = text.codePointAt(i)
            val isSpace = point < 0x20 || point in 0x7F..0x9F || point == 0x20
            if (isSpace) {
                if (!lastWasSpace) out.append(' ')
            } else {
                out.appendCodePoint(point)
            }
            lastWasSpace = isSpace
            i += Character.charCount(point)
        }
        if (out.endsWith(" ")) out.setLength(out.length - 1)
        return out.toString()
    }

    /** The first [limit] code points, with any space left at the end trimmed. */
    private fun shorten(text: String, limit: Int): Pair<String, Boolean> {
        if (text.codePointCount(0, text.length) <= limit) return text to false
        return text.substring(0, text.offsetByCodePoints(0, limit)).trimEnd(' ') to true
    }

    private fun readName(root: Map<String, ThemeFileJson.Value>, notes: Notes): String {
        val name = (root["name"] as? ThemeFileJson.Value.Text)?.let { cleanText(it.value) }.orEmpty()
        if (name.isEmpty()) {
            notes.add("nameMissing")
            return UNTITLED_NAME
        }
        val (short, shortened) = shorten(name, MAX_NAME_LENGTH)
        if (shortened) notes.add("nameShortened")
        return short
    }

    private fun readAuthor(root: Map<String, ThemeFileJson.Value>, notes: Notes): String? {
        val raw = root["author"] ?: return null
        if (raw !is ThemeFileJson.Value.Text) {
            notes.add("invalidValue", "author")
            return null
        }
        val author = cleanText(raw.value)
        if (author.isEmpty()) return null
        val (short, shortened) = shorten(author, MAX_AUTHOR_LENGTH)
        if (shortened) notes.add("authorShortened")
        return short
    }

    private fun <T> readChoice(root: Map<String, ThemeFileJson.Value>, key: String, values: Map<String, T>, fallback: T, notes: Notes): T {
        val raw = root[key] ?: return fallback
        val choice = (raw as? ThemeFileJson.Value.Text)?.let { values[it.value] }
        if (choice != null) return choice
        notes.add("invalidValue", key)
        return fallback
    }

    private fun readRange(root: Map<String, ThemeFileJson.Value>, key: String, range: ThemeFileRange, notes: Notes): Double {
        val raw = root[key] ?: return range.defaultValue
        if (raw !is ThemeFileJson.Value.Number) {
            notes.add("invalidValue", key)
            return range.defaultValue
        }
        val clamped = raw.value.coerceIn(range.min, range.max)
        if (clamped != raw.value) notes.add("rangeAdjusted", key)
        return floor(clamped * 100 + 0.5) / 100
    }

    private fun ink(key: String): ThemeFileRgb = ThemeFileColor.parse(INKS.getValue(key)) ?: BLACK

    private fun readColors(colors: Map<String, ThemeFileJson.Value>, accent0: ThemeFileRgb, chrome: ThemeFileChrome, notes: Notes): ThemeFileColors {
        val given = mutableMapOf<String, ThemeFileRgb>()
        for (key in OPTIONAL_COLOR_KEYS) {
            val raw = colors[key] ?: continue
            val color = (raw as? ThemeFileJson.Value.Text)?.let { ThemeFileColor.parse(it.value) }
            if (color != null) given[key] = color else notes.add("invalidValue", key)
        }

        val surfaces = mutableMapOf<String, ThemeFileRgb>()
        SURFACE_KEYS.forEachIndexed { index, key ->
            surfaces[key] = given[key] ?: if (chrome == ThemeFileChrome.Oled) {
                ThemeFileColor.parse(OLED_LADDER[index]) ?: BLACK
            } else {
                ThemeFileColor.tintedDark(accent0, TINTED_BRIGHTNESS[index])
            }
        }
        if (chrome == ThemeFileChrome.Oled && surfaces["canvas"] != BLACK) {
            surfaces["canvas"] = BLACK
            notes.add("oledCanvas")
        }
        for ((surfaceKey, inkKey) in SURFACE_TEXT_FLOORS) {
            val text = ink(inkKey)
            val surface = surfaces.getValue(surfaceKey)
            if (ThemeFileColor.contrast(text, surface) < TEXT_CONTRAST_FLOOR) {
                surfaces[surfaceKey] = ThemeFileColor.adjust(surface, false) { ThemeFileColor.contrast(text, it) >= TEXT_CONTRAST_FLOOR }
                notes.add("contrastDarkened", surfaceKey)
            }
        }
        val canvas = surfaces.getValue("canvas")
        val surface1 = surfaces.getValue("surface1")

        var accent = accent0
        if (ThemeFileColor.contrast(accent, canvas) < UI_CONTRAST_FLOOR) {
            accent = ThemeFileColor.adjust(accent, true) { ThemeFileColor.contrast(it, canvas) >= UI_CONTRAST_FLOOR }
            notes.add("contrastLightened", "accent")
        }
        val dark = ink("inkDark")
        val light = ink("inkLight")
        if (maxOf(ThemeFileColor.contrast(dark, accent), ThemeFileColor.contrast(light, accent)) < TEXT_CONTRAST_FLOOR) {
            accent = ThemeFileColor.adjust(accent, true) { ThemeFileColor.contrast(dark, it) >= TEXT_CONTRAST_FLOOR }
            notes.add("contrastLightened", "accent")
        }
        val onAccent = if (ThemeFileColor.contrast(dark, accent) >= ThemeFileColor.contrast(light, accent)) dark else light

        var accentBright = given["accentBright"] ?: ThemeFileColor.mix(accent, true, ACCENT_BRIGHT_MIX_STEPS)
        if (ThemeFileColor.contrast(accentBright, canvas) < UI_CONTRAST_FLOOR) {
            accentBright = ThemeFileColor.adjust(accentBright, true) { ThemeFileColor.contrast(it, canvas) >= UI_CONTRAST_FLOOR }
            notes.add("contrastLightened", "accentBright")
        }
        val ringPasses = { c: ThemeFileRgb ->
            ThemeFileColor.contrast(c, canvas) >= UI_CONTRAST_FLOOR && ThemeFileColor.contrast(c, surface1) >= UI_CONTRAST_FLOOR
        }
        var focusRing = given["focusRing"] ?: accentBright
        if (!ringPasses(focusRing)) {
            focusRing = ThemeFileColor.adjust(focusRing, true, ringPasses)
            notes.add("contrastLightened", "focusRing")
        }
        val scrim = ink("playerScrim")
        var playerAccent = given["playerAccent"] ?: accent
        if (ThemeFileColor.contrast(playerAccent, scrim) < UI_CONTRAST_FLOOR) {
            playerAccent = ThemeFileColor.adjust(playerAccent, true) { ThemeFileColor.contrast(it, scrim) >= UI_CONTRAST_FLOOR }
            notes.add("contrastLightened", "playerAccent")
        }
        fun hex(key: String) = ThemeFileColor.hex(surfaces.getValue(key))
        return ThemeFileColors(
            accent = ThemeFileColor.hex(accent), accentBright = ThemeFileColor.hex(accentBright),
            onAccent = ThemeFileColor.hex(onAccent), canvas = hex("canvas"), surface1 = hex("surface1"),
            surface2 = hex("surface2"), surface3 = hex("surface3"), hairline = hex("hairline"),
            focusRing = ThemeFileColor.hex(focusRing), playerAccent = ThemeFileColor.hex(playerAccent),
        )
    }

    private fun readWebCss(root: Map<String, ThemeFileJson.Value>, notes: Notes): String? {
        val raw = root["webCss"] ?: return null
        if (raw !is ThemeFileJson.Value.Text) {
            notes.add("invalidValue", "webCss")
            return null
        }
        if (utf8Length(raw.value) > MAX_WEB_CSS_BYTES) {
            notes.add("webCssTooLarge")
            return null
        }
        // Cleaning can make the styles longer (a < in quotes becomes \3c, one in a built in image %3C, and open quotes
        // get closed), so the cap applies to what is kept too. That keeps every theme VortX writes out well under 64 KB.
        val cleaned = ThemeCss.sanitize(raw.value)
        if (utf8Length(cleaned.css) > MAX_WEB_CSS_BYTES) {
            notes.add("webCssTooLarge")
            return null
        }
        cleaned.notes.forEach { notes.add(it) }
        return cleaned.css.ifEmpty { null }
    }

    // Writing

    private fun jsonString(text: String): String {
        val out = StringBuilder("\"")
        for (c in text) {
            when {
                c == '"' -> out.append("\\\"")
                c == '\\' -> out.append("\\\\")
                c == '\n' -> out.append("\\n")
                c == '\r' -> out.append("\\r")
                c == '\t' -> out.append("\\t")
                c == '\b' -> out.append("\\b")
                c == '\u000C' -> out.append("\\f")
                c.code < 0x20 -> out.append("\\u").append(String.format(Locale.ROOT, "%04x", c.code))
                else -> out.append(c)
            }
        }
        return out.append('"').toString()
    }

    private fun twoPlaces(value: Double) = String.format(Locale.ROOT, "%.2f", value)

    /** The one canonical way to write a theme: fixed field order, no spaces, numbers to two places. */
    fun encode(theme: ThemeFileTheme): String {
        val c = theme.colors
        val out = StringBuilder()
        out.append("{\"format\":").append(jsonString(FORMAT)).append(",\"version\":").append(VERSION)
        out.append(",\"name\":").append(jsonString(theme.name))
        theme.author?.let { out.append(",\"author\":").append(jsonString(it)) }
        out.append(",\"chrome\":").append(jsonString(theme.chrome.wire)).append(",\"colors\":{")
        val pairs = listOf(
            "accent" to c.accent, "accentBright" to c.accentBright, "onAccent" to c.onAccent, "canvas" to c.canvas,
            "surface1" to c.surface1, "surface2" to c.surface2, "surface3" to c.surface3, "hairline" to c.hairline,
            "focusRing" to c.focusRing, "playerAccent" to c.playerAccent,
        )
        out.append(pairs.joinToString(",") { (key, value) -> jsonString(key) + ":" + jsonString(value) })
        out.append("},\"textScale\":").append(twoPlaces(theme.textScale))
        out.append(",\"cornerScale\":").append(twoPlaces(theme.cornerScale))
        out.append(",\"depth\":").append(jsonString(theme.depth.wire))
        theme.webCss?.let { out.append(",\"webCss\":").append(jsonString(it)) }
        return out.append('}').toString()
    }
}
