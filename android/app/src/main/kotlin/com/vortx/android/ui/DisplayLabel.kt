package com.vortx.android.ui

import android.graphics.Paint
import java.util.Locale

private const val FIELD_LIMIT = 8192
private const val FIRST_REGIONAL = 0x1f1e6
private const val LAST_REGIONAL = FIRST_REGIONAL + 25
private val reference = Regex("""&(#(?:[xX][0-9a-fA-F]{1,8}|[0-9]{1,10})|[A-Za-z][A-Za-z0-9]{1,30});""")
private val lineBreak = Regex("""\r\n?|\n|\u0085|\u2028|\u2029|<br[ \t]*/?>""", RegexOption.IGNORE_CASE)
private val controls = Regex("""[\u0000-\u0008\u000B-\u001F\u007F-\u009F\u061C\u200B\u200E\u200F\u202A-\u202E\u2066-\u206F\uFEFF]""")
private val displayIsolates = Regex("""[\u2066\u2068\u2069]""")
private val word = Regex("""\S+""")
private val fileName = Regex("""(?i)\.(?:mkv|mp4|m4v|avi|mov|webm|ts|m2ts|srt|ass|vtt|nzb|torrent)(?=\s|$)""")

// Keep the vocabulary finite. Unknown references stay legible, and no input is fed to an HTML renderer.
private val named = buildMap {
    putAll(mapOf(
        "amp" to "&", "AMP" to "&", "lt" to "<", "LT" to "<", "gt" to ">", "GT" to ">",
        "quot" to "\"", "QUOT" to "\"", "apos" to "'", "nbsp" to " ", "ensp" to " ", "emsp" to " ",
        "thinsp" to " ", "ndash" to "–", "mdash" to "—", "hellip" to "…", "trade" to "™",
        "lsquo" to "‘", "rsquo" to "’", "ldquo" to "“", "rdquo" to "”", "bdquo" to "„",
        "bull" to "•", "euro" to "€", "lrm" to "", "rlm" to "", "zwj" to "\u200d", "zwnj" to "\u200c",
        "NewLine" to "\n", "Tab" to " ", "colon" to ":", "sol" to "/", "vert" to "|", "hearts" to "♥",
        "larr" to "←", "rarr" to "→", "times" to "×", "OElig" to "Œ", "oelig" to "œ",
    ))
    // ISO Latin-1 named references follow code-point order from U+00A1 to U+00FF.
    ("iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr " +
        "deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest " +
        "Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml " +
        "ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig " +
        "agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml " +
        "eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml")
        .split(' ').forEachIndexed { i, key -> put(key, (0xa1 + i).toChar().toString()) }
}

private fun decode(match: MatchResult): String {
    val name = match.groupValues[1]
    if (name[0] != '#') return named[name] ?: match.value
    val code = if (name[1].lowercaseChar() == 'x') name.substring(2).toIntOrNull(16) else name.substring(1).toIntOrNull()
    if (code == null || !Character.isValidCodePoint(code) || code in 0xd800..0xdfff) return match.value
    return String(Character.toChars(code))
}

private fun String.bounded(): String {
    if (length <= FIELD_LIMIT) return this
    var end = 0
    var left = FIELD_LIMIT
    while (end < length && left-- > 0) end += Character.charCount(codePointAt(end))
    return if (end == length) this else substring(0, end) + "…"
}

// A host without a working font backend cannot tell whether a flag is supported.
private val flagPaint by lazy { runCatching { Paint().takeIf { it.hasGlyph("A") } }.getOrNull() }

private fun deviceHasFlag(pair: String): Boolean = runCatching { flagPaint?.hasGlyph(pair) }.getOrNull() ?: true

private fun String.readableFlags(locale: Locale, hasFlag: (String) -> Boolean): String {
    if (none { it.isSurrogate() }) return this
    val flags = mutableMapOf<String, String>()
    return buildString {
        var i = 0
        while (i < this@readableFlags.length) {
            val first = this@readableFlags.codePointAt(i)
            val second = if (first in FIRST_REGIONAL..LAST_REGIONAL && i + 2 < this@readableFlags.length)
                this@readableFlags.codePointAt(i + 2) else -1
            if (second in FIRST_REGIONAL..LAST_REGIONAL) {
                val pair = this@readableFlags.substring(i, i + 4)
                append(flags.getOrPut(pair) {
                    if (hasFlag(pair)) pair else {
                        val code = "" + ('A' + (first - FIRST_REGIONAL)) + ('A' + (second - FIRST_REGIONAL))
                        val region = Locale.Builder().setRegion(code).build().getDisplayCountry(locale)
                        "[${region.ifBlank { code }}]"
                    }
                })
                i += 4
            } else {
                appendCodePoint(if (first in 0xd800..0xdfff) 0xfffd else first)
                i += Character.charCount(first)
            }
        }
    }
}

private fun Int.rtl() = when (Character.getDirectionality(this)) {
    Character.DIRECTIONALITY_RIGHT_TO_LEFT, Character.DIRECTIONALITY_RIGHT_TO_LEFT_ARABIC -> true
    else -> false
}

// Resolve each paragraph independently. Treat times, episode codes and adjacent Latin words
// as one LTR run so punctuation and the order of the words survive an RTL surround.
private fun String.isolateLine(): String {
    var i = 0
    while (i < length && !codePointAt(i).rtl()) i += Character.charCount(codePointAt(i))
    if (i == length) return this
    return buildString {
        append('\u2068')
        var end = 0
        var start = -1
        var until = 0
        fun flush() {
            if (start < 0) return
            append(this@isolateLine, end, start)
            append('\u2066').append(this@isolateLine, start, until).append('\u2069')
            end = until
            start = -1
        }
        i = 0
        while (i < this@isolateLine.length) {
            val cp = this@isolateLine.codePointAt(i)
            val next = i + Character.charCount(cp)
            when {
                cp.rtl() -> flush()
                Character.isDigit(cp) || Character.getDirectionality(cp) == Character.DIRECTIONALITY_LEFT_TO_RIGHT -> {
                    if (start < 0) start = i
                    until = next
                }
                Character.getType(cp) == Character.NON_SPACING_MARK.toInt() -> until = next
            }
            i = next
        }
        flush()
        append(this@isolateLine, end, this@isolateLine.length).append('\u2069')
    }
}

/** Only for display fields at the UI boundary. Keep the model and route, search and file keys raw. */
internal fun String.displayLabel(
    multiline: Boolean = false,
    locale: Locale = Locale.getDefault(),
    hasFlag: (String) -> Boolean = ::deviceHasFlag,
    fullReader: Boolean = false,
    allowed: ((String) -> Boolean)? = null,
): String {
    val raw = bounded()
    if (allowed?.invoke(raw) == false) return ""
    if (raw.all { it in ' '..'~' && it != '&' && it != '<' }) return raw
    var value = raw
    if ('&' in raw && ';' in raw) {
        for (pass in 1..2) {
            val decoded = reference.replace(value, ::decode)
            if (decoded == value) break
            if (allowed?.invoke(decoded) == false) return ""
            value = decoded
        }
        if (value != raw && ("://" in value || fileName.containsMatchIn(value))) {
            // A synopsis can also contain literal addresses or release filenames.
            value = word.replace(raw) { match ->
                val token = match.value
                if ('&' !in token) token else {
                    val text = reference.replace(reference.replace(token, ::decode), ::decode)
                    if ("://" in text || fileName.containsMatchIn(text)) token else text
                }
            }
        }
    }
    val readable = controls.replace(lineBreak.replace(value, if (multiline) "\n" else " "), "")
        .replace('\t', ' ').replace('\u00a0', ' ').readableFlags(locale, hasFlag)
        .let { if (fullReader) it else it.bounded() }
    if (allowed?.invoke(readable) == false) return ""
    return if ('\n' in readable) readable.lineSequence().joinToString("\n") { it.isolateLine() }
        else readable.isolateLine()
}

/** Speech already has a reading order. Strip only the trusted display markers before matching facts. */
internal fun String.forSpeech(): String = displayIsolates.replace(this, "")

/** Only the full reader needs the complete text. Each visible block is decoded and isolated separately. */
internal fun String.readingBlocks(): List<String> {
    if (length <= FIELD_LIMIT) return listOf(this)
    val result = mutableListOf<String>()
    var start = 0
    while (length - start > FIELD_LIMIT) {
        val limit = start + FIELD_LIMIT
        // Prefer a word boundary. If a long unbroken passage crosses the edge, keep references,
        // surrogate pairs, emoji modifiers and flags together.
        var end = (limit downTo limit - 2048).firstOrNull { this[it - 1].isWhitespace() && this[it - 1] != '\r' }
            ?: limit
        // Whitespace can itself be inside a break such as &amp;lt;br /&amp;gt;.
        val escape = substring(end - 96, end).indexOfAny(charArrayOf('&', '<'))
        if (escape >= 0) end = end - 96 + escape
        if (this[end].isLowSurrogate() || this[end] == '\n' && this[end - 1] == '\r') end--
        val earliest = end - 256
        while (end > earliest) {
            val next = codePointAt(end)
            val prev = codePointBefore(end)
            if (next !in 0x1f3fb..0x1f3ff && next != 0x200d && prev != 0x200d &&
                !(next in FIRST_REGIONAL..LAST_REGIONAL && prev in FIRST_REGIONAL..LAST_REGIONAL) &&
                Character.getType(next) != Character.NON_SPACING_MARK.toInt()) break
            end -= Character.charCount(prev)
        }
        result += substring(start, end)
        start = end
    }
    result += substring(start)
    return result
}
