package com.vortx.android.player.subtitles

import java.text.Normalizer
import java.util.Locale

/**
 * The search of "Match a line I heard" (design S3): a line is listed when its words hold the words typed,
 * whatever their case, accents, apostrophes and punctuation. Every app follows the same rules (the shared
 * lineSearchKey and lineSearch vectors), so one search lists the same lines everywhere. Pure: no Android type.
 */
object SubtitleLineSearch {
    /** A listed line: its index in the file, and its text. */
    data class Line(val index: Int, val text: String)

    /** The matching lines in order, by their index in the file, and the one to focus. */
    data class Listing(val lines: List<Int>, val focus: Int?)

    /** Dropped before anything else, so "don't", "don’t" and "dont" are the same word. */
    private val APOSTROPHES = setOf(0x27, 0x2018, 0x2019, 0x2BC, 0x60, 0xB4, 0xFF07)
    private const val FINAL_SIGMA = 0x3C2
    private const val SIGMA = 0x3C3
    private val MARKS = setOf(
        Character.NON_SPACING_MARK, Character.COMBINING_SPACING_MARK, Character.ENCLOSING_MARK,
    ).map(Byte::toInt).toSet()
    private val WORD_PARTS = setOf(
        Character.UPPERCASE_LETTER, Character.LOWERCASE_LETTER, Character.TITLECASE_LETTER,
        Character.MODIFIER_LETTER, Character.OTHER_LETTER, Character.DECIMAL_DIGIT_NUMBER,
        Character.LETTER_NUMBER, Character.OTHER_NUMBER,
    ).map(Byte::toInt).toSet()

    /**
     * The text a search compares: no apostrophes, lower case, compatibility decomposed with every combining mark
     * removed, final sigma as sigma, and each run of anything that is neither a letter nor a number as one space,
     * trimmed.
     */
    fun key(text: String): String {
        val kept = StringBuilder(text.length)
        text.codePoints().forEach { if (it !in APOSTROPHES) kept.appendCodePoint(it) }
        val decomposed = Normalizer.normalize(kept.toString().lowercase(Locale.ROOT), Normalizer.Form.NFKD)
        val key = StringBuilder(decomposed.length)
        var gap = false
        decomposed.codePoints().forEach { point ->
            val type = Character.getType(point)
            when {
                type in MARKS -> Unit
                type in WORD_PARTS -> {
                    if (gap && key.isNotEmpty()) key.append(' ')
                    gap = false
                    key.appendCodePoint(if (point == FINAL_SIGMA) SIGMA else point)
                }
                else -> gap = true
            }
        }
        return key.toString()
    }

    /** Whether [query] searches at all: one with no letter or number lists every line. */
    fun searches(query: String): Boolean = key(query).isNotEmpty()

    /**
     * The [lines] whose key holds the key of [query], in order, and the line to focus: [selected] while it is
     * listed, else the listed line nearest to it (the earlier on a tie), else the first. Every line, and
     * [selected] as it is, for a query that does not search. Keys of whole strings compare the same by UTF-16
     * unit as by code point.
     */
    fun filter(lines: List<Line>, query: String, selected: Int?): Listing {
        val wanted = key(query)
        if (wanted.isEmpty()) return Listing(lines.map(Line::index), selected)
        val matches = lines.filter { wanted in key(it.text) }.map(Line::index)
        val focus = if (selected == null) {
            matches.firstOrNull()
        } else {
            matches.minByOrNull { kotlin.math.abs(it.toLong() - selected) }
        }
        return Listing(matches, focus)
    }
}
