package com.vortx.android.ui.theme

/**
 * A small, strict JSON reader for theme files. org.json keeps the last copy of a field named twice and reads loose
 * text it should refuse, while other readers refuse that or keep the first copy, so a shared theme could look
 * different on two devices. This reader follows RFC 8259 exactly, refuses duplicate field names and anything nested
 * deeper than the theme limit, and turns a lone surrogate escape into U+FFFD. The Apple (ThemeFileJSON.swift) and web
 * (themeJson.ts) twins follow the same rules.
 */
internal object ThemeFileJson {
    sealed interface Value {
        data object Null : Value
        data class Bool(val value: Boolean) : Value
        data class Number(val value: Double) : Value
        data class Text(val value: String) : Value
        data class Array(val items: List<Value>) : Value
        /** Fields in file order. */
        data class Object(val fields: LinkedHashMap<String, Value>) : Value
    }

    /** The file's value, or null when it isn't strict JSON within [maxDepth] levels. A leading byte order mark is skipped. */
    fun read(text: String, maxDepth: Int): Value? {
        val body = if (text.startsWith('﻿')) text.substring(1) else text
        return try {
            Reader(body, maxDepth).document()
        } catch (_: Malformed) {
            null
        }
    }

    private class Malformed : RuntimeException(null, null, false, false)

    private val NUMBER = Regex("""-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?""")
    private val SIMPLE_ESCAPES = mapOf('"' to '"', '\\' to '\\', '/' to '/', 'b' to '\b', 'f' to '\u000C', 'n' to '\n', 'r' to '\r', 't' to '\t')

    private class Reader(private val s: String, private val maxDepth: Int) {
        private var p = 0

        fun document(): Value {
            val value = value(0)
            space()
            if (p != s.length) throw Malformed()
            return value
        }

        private fun at(i: Int): Char? = if (i < s.length) s[i] else null

        private fun space() {
            while (p < s.length && (s[p] == ' ' || s[p] == '\t' || s[p] == '\n' || s[p] == '\r')) p++
        }

        private fun value(depth: Int): Value {
            space()
            when (at(p)) {
                '{' -> return obj(depth + 1)
                '[' -> return array(depth + 1)
                '"' -> return Value.Text(string())
                else -> Unit
            }
            for ((word, value) in listOf("true" to Value.Bool(true), "false" to Value.Bool(false), "null" to Value.Null)) {
                if (s.startsWith(word, p)) {
                    p += word.length
                    return value
                }
            }
            val match = NUMBER.matchAt(s, p) ?: throw Malformed()
            p += match.value.length
            return Value.Number(match.value.toDouble())
        }

        private fun obj(depth: Int): Value {
            if (depth > maxDepth) throw Malformed()
            p++
            val fields = LinkedHashMap<String, Value>()
            space()
            if (at(p) == '}') {
                p++
                return Value.Object(fields)
            }
            while (true) {
                space()
                if (at(p) != '"') throw Malformed()
                val key = string()
                if (fields.containsKey(key)) throw Malformed()
                space()
                if (at(p) != ':') throw Malformed()
                p++
                fields[key] = value(depth)
                space()
                val next = at(p++)
                if (next == '}') return Value.Object(fields)
                if (next != ',') throw Malformed()
            }
        }

        private fun array(depth: Int): Value {
            if (depth > maxDepth) throw Malformed()
            p++
            val items = ArrayList<Value>()
            space()
            if (at(p) == ']') {
                p++
                return Value.Array(items)
            }
            while (true) {
                items += value(depth)
                space()
                val next = at(p++)
                if (next == ']') return Value.Array(items)
                if (next != ',') throw Malformed()
            }
        }

        private fun hex4(i: Int): Int? {
            if (i + 4 > s.length) return null
            var value = 0
            for (j in i until i + 4) {
                val digit = Character.digit(s[j], 16)
                if (digit < 0 || s[j].code > 0x7F) return null
                value = value * 16 + digit
            }
            return value
        }

        private fun string(): String {
            p++
            val out = StringBuilder()
            while (true) {
                val c = at(p) ?: throw Malformed()
                if (c == '"') {
                    p++
                    return out.toString()
                }
                if (c.code < 0x20) throw Malformed()
                if (c != '\\') {
                    out.append(c)
                    p++
                    continue
                }
                val e = at(p + 1) ?: throw Malformed()
                val simple = SIMPLE_ESCAPES[e]
                if (simple != null) {
                    out.append(simple)
                    p += 2
                    continue
                }
                if (e != 'u') throw Malformed()
                val unit = hex4(p + 2) ?: throw Malformed()
                p += 6
                if (unit in 0xD800..0xDBFF && at(p) == '\\' && at(p + 1) == 'u') {
                    val low = hex4(p + 2)
                    if (low != null && low in 0xDC00..0xDFFF) {
                        out.append(unit.toChar()).append(low.toChar())
                        p += 6
                        continue
                    }
                }
                out.append(if (unit in 0xD800..0xDFFF) '�' else unit.toChar())
            }
        }
    }
}
