package com.vortx.android.ui.theme

/**
 * The custom web styles cleaner for version 1 theme files (the `webCss` block). Android never applies web styles, but
 * it reads, checks and passes on theme files, so it cleans the styles exactly as the web does and every device writes
 * the same theme back out. The rules are an allowlist (see webapp/src/lib/themeCss.ts for the full reasoning, and
 * ThemeCSS.swift for the Apple twin):
 *
 * - Comments, and every removed piece, become one space, so two halves can never join into a new word.
 * - Text inside quotes is kept, with `<` written as the CSS escape `\3c ` (same meaning).
 * - Backslash escapes outside quotes are removed.
 * - Only the @ rules in [ALLOWED_AT_RULES] stay; any other @ rule (with @import first among them) goes whole.
 * - Only the functions in [ALLOWED_FUNCTIONS] stay; any other goes with its brackets. `url()` stays only for a built in
 *   image (a data:image link of a type in [ALLOWED_DATA_IMAGES]), with `<` percent encoded.
 * - Control characters and a `<` outside quotes are removed.
 *
 * The steps work on UTF-16 units, like the Apple and web twins, so all three agree character for character.
 */
object ThemeCss {
    val ALLOWED_AT_RULES = listOf("media", "supports", "keyframes", "-webkit-keyframes", "container", "layer")

    val ALLOWED_FUNCTIONS = listOf(
        "rgb", "rgba", "hsl", "hsla", "hwb", "lab", "lch", "oklab", "oklch", "color", "color-mix", "light-dark",
        "calc", "min", "max", "clamp", "round", "mod", "rem", "abs", "sign", "sin", "cos", "tan", "asin", "acos", "atan",
        "atan2", "pow", "sqrt", "hypot", "log", "exp",
        "var", "env",
        "linear-gradient", "radial-gradient", "conic-gradient", "repeating-linear-gradient", "repeating-radial-gradient",
        "repeating-conic-gradient",
        "translate", "translatex", "translatey", "translatez", "translate3d", "rotate", "rotatex", "rotatey", "rotatez",
        "rotate3d", "scale", "scalex", "scaley", "scalez", "scale3d", "skew", "skewx", "skewy", "matrix", "matrix3d",
        "perspective",
        "cubic-bezier", "steps", "linear",
        "blur", "brightness", "contrast", "drop-shadow", "grayscale", "hue-rotate", "invert", "opacity", "saturate", "sepia",
        "minmax", "repeat", "fit-content", "counter", "counters",
        "inset", "circle", "ellipse", "polygon",
        "not", "is", "where", "has", "nth-child", "nth-last-child", "nth-of-type", "nth-last-of-type", "lang", "dir",
        "selector",
    )

    val ALLOWED_DATA_IMAGES = listOf("png", "jpeg", "gif", "webp", "avif", "svg+xml")

    /** The web styles notes, in the order a theme lists them (each at most once). */
    val NOTE_ORDER = listOf("webCssImport", "webCssLinks", "webCssRules", "webCssFunctions", "webCssEscapes", "webCssCharacters")

    data class Result(val css: String, val notes: List<String>)

    private val AT_RULE_SET = ALLOWED_AT_RULES.toSet()
    private val FUNCTION_SET = ALLOWED_FUNCTIONS.toSet()
    private val DATA_PREFIXES = ALLOWED_DATA_IMAGES.flatMap { listOf("data:image/$it;", "data:image/$it,") }

    /**
     * Clean one theme's custom web styles. The result can be longer than the input, so the caller checks the 16 KB size
     * cap on both.
     */
    fun sanitize(input: String): Result {
        val flags = mutableSetOf<String>()
        val css = Cleaner(normalise(input, flags), flags).run()
        return Result(css, NOTE_ORDER.filter { it in flags })
    }

    /** Line endings become \n (as CSS itself reads them) and control characters other than tab and \n go. */
    private fun normalise(input: String, flags: MutableSet<String>): String {
        val out = StringBuilder(input.length)
        var i = 0
        while (i < input.length) {
            val c = input[i]
            when {
                c == '\r' -> {
                    out.append('\n')
                    if (i + 1 < input.length && input[i + 1] == '\n') i++
                }
                c == '\u000C' -> out.append('\n')
                (c.code < 0x20 && c != '\t' && c != '\n') || c.code == 0x7F -> flags += "webCssCharacters"
                else -> out.append(c)
            }
            i++
        }
        return out.toString()
    }

    private fun isAsciiLetter(c: Char) = c in 'A'..'Z' || c in 'a'..'z'
    private fun isIdentStart(c: Char?) = c != null && (isAsciiLetter(c) || c == '_' || c == '-' || c.code >= 0x80)
    private fun isIdentChar(c: Char?) = isIdentStart(c) || (c != null && c in '0'..'9')
    private fun isHex(c: Char?) = c != null && (c in '0'..'9' || c in 'A'..'F' || c in 'a'..'f')
    private fun isSpace(c: Char?) = c == ' ' || c == '\t' || c == '\n'

    /** ASCII only lower casing, so the answer never depends on the device's language. */
    private fun asciiLower(text: CharSequence): String =
        buildString(text.length) { text.forEach { append(if (it in 'A'..'Z') it + 32 else it) } }

    private class Cleaner(private val s: String, private val flags: MutableSet<String>) {
        private val out = StringBuilder()
        private var i = 0

        private fun at(j: Int): Char? = if (j >= 0 && j < s.length) s[j] else null

        /** Past a quoted string that starts at [start]: its closing quote, a line end (left in place) or the end. */
        private fun skipString(start: Int): Int {
            val quote = s[start]
            var j = start + 1
            while (j < s.length) {
                val c = s[j]
                if (c == quote) return j + 1
                if (c == '\n') return j
                j += if (c == '\\') 2 else 1
            }
            return s.length
        }

        /** Past the bracket that closes one already open at [start]. */
        private fun skipBrackets(start: Int): Int {
            var depth = 1
            var j = start
            while (j < s.length) {
                val c = s[j]
                if (c == '"' || c == '\'') { j = skipString(j); continue }
                if (c == '\\') { j += 2; continue }
                if (c == '(') depth++ else if (c == ')') { depth--; if (depth == 0) return j + 1 }
                j++
            }
            return s.length
        }

        /** Past the brace that closes one already open at [start]. */
        private fun skipBlock(start: Int): Int {
            var depth = 1
            var j = start
            while (j < s.length) {
                val c = s[j]
                if (c == '"' || c == '\'') { j = skipString(j); continue }
                if (c == '\\') { j += 2; continue }
                if (c == '{') depth++ else if (c == '}') { depth--; if (depth == 0) return j + 1 }
                j++
            }
            return s.length
        }

        /** Past a removed @ rule: its `;` or its whole `{ }` block. A `}` that closes the outer block stays. */
        private fun skipAtRule(start: Int): Int {
            var depth = 0
            var j = start
            while (j < s.length) {
                val c = s[j]
                if (c == '"' || c == '\'') { j = skipString(j); continue }
                if (c == '\\') { j += 2; continue }
                if (c == '(') {
                    depth++
                } else if (c == ')') {
                    depth = maxOf(0, depth - 1)
                } else if (depth == 0) {
                    if (c == ';') return j + 1
                    if (c == '}') return j
                    if (c == '{') return skipBlock(j + 1)
                }
                j++
            }
            return s.length
        }

        private fun isBuiltInImage(link: String): Boolean {
            val lower = asciiLower(link)
            return DATA_PREFIXES.any { lower.startsWith(it) }
        }

        /** `url(` with [start] just past the bracket: kept only for a built in image, otherwise removed with a note. */
        private fun url(start: Int): Int {
            var k = start
            while (isSpace(at(k))) k++
            val quote = at(k)
            val quoted = quote == '"' || quote == '\''
            var link: String? = null
            var end = -1
            if (quoted) {
                var e = k + 1
                while (true) {
                    val c = at(e) ?: break
                    if (c == quote || c == '\n' || c == '\\') break
                    e++
                }
                if (at(e) == quote) { link = s.substring(k + 1, e); end = e + 1 }
            } else {
                var e = k
                while (true) {
                    val c = at(e) ?: break
                    if (c == ' ' || c == '\t' || c == '\n' || c == ')' || c == '"' || c == '\'' || c == '(' || c == '\\') break
                    e++
                }
                if (e > k) { link = s.substring(k, e); end = e }
            }
            if (link != null) {
                while (isSpace(at(end))) end++
                if (at(end) == ')' && isBuiltInImage(link)) {
                    val q = if (quoted) quote.toString() else ""
                    out.append("url(").append(q).append(link.replace("<", "%3C")).append(q).append(')')
                    return end + 1
                }
            }
            flags += "webCssLinks"
            out.append(' ')
            return skipBrackets(start)
        }

        /** A quoted string at [start], kept as written but closed, with `<` written as `\3c `. */
        private fun string(start: Int): Int {
            val quote = s[start]
            out.append(quote)
            var j = start + 1
            while (j < s.length) {
                val c = s[j]
                if (c == quote) { j++; break }
                if (c == '\n') break
                if (c == '\\') {
                    if (j + 1 >= s.length) { j++; break }
                    if (s[j + 1] == '<') { out.append("\\3c "); j += 2; continue }
                    out.append(s, j, j + 2)
                    j += 2
                    continue
                }
                if (c == '<') out.append("\\3c ") else out.append(c)
                j++
            }
            out.append(quote)
            return j
        }

        /** A backslash escape outside quotes at [start]: removed whole (hex digits and one space, or one character). */
        private fun escape(start: Int): Int {
            var j = start + 1
            if (isHex(at(j))) {
                var e = j
                while (e < s.length && e - j < 6 && isHex(at(e))) e++
                if (isSpace(at(e))) e++
                j = e
            } else {
                val c = at(j)
                if (c != null && c != '\n') {
                    val next = at(j + 1)
                    j += if (c.isHighSurrogate() && next != null && next.isLowSurrogate()) 2 else 1
                }
            }
            flags += "webCssEscapes"
            out.append(' ')
            return j
        }

        private fun identEnd(start: Int): Int {
            var e = start
            while (isIdentChar(at(e))) e++
            return e
        }

        fun run(): String {
            while (i < s.length) {
                val c = s[i]
                when {
                    c == '/' && at(i + 1) == '*' -> {
                        val close = s.indexOf("*/", i + 2)
                        i = if (close < 0) s.length else close + 2
                        out.append(' ')
                    }
                    c == '"' || c == '\'' -> i = string(i)
                    c == '\\' -> i = escape(i)
                    c == '<' -> {
                        flags += "webCssCharacters"
                        out.append(' ')
                        i++
                    }
                    c == '@' && isIdentStart(at(i + 1)) -> {
                        val end = identEnd(i + 1)
                        val lower = asciiLower(s.subSequence(i + 1, end))
                        if (lower in AT_RULE_SET) {
                            out.append(s, i, end)
                            i = end
                        } else {
                            flags += if (lower == "import") "webCssImport" else "webCssRules"
                            out.append(' ')
                            i = skipAtRule(end)
                        }
                    }
                    isIdentStart(c) -> {
                        val end = identEnd(i)
                        if (at(end) != '(') {
                            out.append(s, i, end)
                            i = end
                        } else {
                            val lower = asciiLower(s.subSequence(i, end))
                            when {
                                lower == "url" -> i = url(end + 1)
                                lower in FUNCTION_SET -> {
                                    out.append(s, i, end + 1)
                                    i = end + 1
                                }
                                else -> {
                                    flags += "webCssFunctions"
                                    out.append(' ')
                                    i = skipBrackets(end + 1)
                                }
                            }
                        }
                    }
                    else -> {
                        out.append(c)
                        i++
                    }
                }
            }
            return out.toString().trim { it == ' ' || it == '\t' || it == '\n' }
        }
    }
}
