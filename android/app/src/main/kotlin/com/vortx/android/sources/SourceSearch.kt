package com.vortx.android.sources

import com.vortx.android.model.StreamSource
import java.text.Normalizer
import java.util.Locale

/**
 * Source list search. A typed query keeps the rows whose add-on name, release text or parsed facts hold EVERY
 * term; case, accents and full width forms never matter, "4k" finds 2160p and "dolby vision" finds DV. Display
 * only: it never re-ranks, fetches, or changes what Watch or Quality would play.
 *
 * The shared vectors in test/fixtures/source-search-v1.json pin this behaviour, and Apple `SourceSearch.swift`
 * and web `sourceSearch.ts` read the same file, so a search reads the same everywhere. Keep the three in step:
 * normalise, phrases, terms, aliases and the searched words. Pure: no ranker, settings or Android types here.
 */
internal data class SourceSearchQuery(val text: String = "") {
    /** What matching reads; [text] is what the field shows. */
    val terms: List<String> = SourceSearch.terms(text.take(SourceSearch.QUERY_LIMIT))

    /** A query with no terms ("", spaces, punctuation) is no search at all. */
    val isActive: Boolean get() = terms.isNotEmpty()

    /** Show the same alternatives as the matcher. Clip the hint, never the query. */
    val explanation: String
        get() = terms.take(3).joinToString(" and ") { term ->
            SourceSearch.aliases[term]?.joinToString(" or ", "(", ")")
                ?: term.take(term.offsetByCodePoints(0, minOf(24, term.codePointCount(0, term.length)))) + "…"
        } + if (terms.size > 3) " +${terms.size - 3}" else ""

    /**
     * Every term must match. An alias term needs a whole word from its set; any other term needs a word that
     * starts with it, so "kes" already finds KESTREL while typing.
     */
    fun matches(document: SourceSearchDocument): Boolean = terms.all { term ->
        val alternatives = SourceSearch.aliases[term]
        if (alternatives != null) alternatives.any { document.words.contains(" $it ") } else document.words.contains(" $term")
    }

    companion object {
        val EMPTY = SourceSearchQuery()
    }
}

/** The searchable words of one row, built once per list snapshot, never per keystroke. */
internal class SourceSearchDocument(texts: List<String>) {
    /** Space delimited on both ends, so a term match is one substring check. */
    internal val words: String = SourceSearch.words(texts)
}

/** The row's add-on name, release text and parsed facts ([facts]: the quality label unless Other, and tags). */
internal fun sourceSearchDocument(addon: String, source: StreamSource, facts: List<String>): SourceSearchDocument =
    SourceSearchDocument(listOf(addon, source.title, source.description.orEmpty(), source.filename.orEmpty()) + facts)

internal object SourceSearch {
    const val QUERY_LIMIT = 256
    const val TEXT_LIMIT = 16_384

    /** NFKD, lower case without a locale, nonspacing marks dropped, final sigma read as sigma. */
    fun normalize(text: String): String =
        NONSPACING_MARKS.replace(Normalizer.normalize(text, Normalizer.Form.NFKD).lowercase(Locale.ROOT), "")
            .replace('ς', 'σ')

    fun terms(text: String): List<String> {
        var rewritten = normalize(text)
        for ((pattern, word) in PHRASES) rewritten = pattern.replace(rewritten, " $word ")
        return TERM.findAll(rewritten).map { it.value }.distinct().toList()
    }

    fun words(texts: List<String>): String {
        val text = normalize(texts.joinToString(" ").take(TEXT_LIMIT))
        val tokens = PHRASES.filter { (pattern, _) -> pattern.containsMatchIn(text) }.map { it.second }.toMutableList()
        CHANNEL.findAll(text).mapTo(tokens) { it.value }
        for (token in WORD.findAll(text).map { it.value }) {
            tokens += token
            // "ddp5" is also ddp and 5, "x265" is also x and 265, so a short term still finds them.
            val parts = PART.findAll(token).map { it.value }.toList()
            if (parts.size > 1) tokens += parts
        }
        return " " + tokens.distinct().joinToString(" ") + " "
    }

    private val ALIAS_SETS = listOf(
        listOf("4k", "2160", "2160p"), listOf("8k", "4320", "4320p"), listOf("dv", "dovi", "dolbyvision"),
        listOf("hevc", "h265", "x265"), listOf("h264", "x264", "avc"), listOf("ddplus", "ddp", "eac3"),
    )

    val aliases: Map<String, List<String>> = buildMap {
        for (set in ALIAS_SETS) for (term in set) put(term, set)
        // One way only: HDR finds HDR10, HDR10+ and HLG, while HDR10 does not find a plain HDR release.
        // HDRip is a rip, never HDR, which is why these are whole words.
        put("hdr", listOf("hdr", "hdr10", "hdr10plus", "hlg"))
        put("hdr10", listOf("hdr10", "hdr10plus"))
    }

    private const val SEP = "[ \\t\\n\\r._-]"

    /** Order matters for a query: each phrase is replaced in turn. */
    private val PHRASES: List<Pair<Regex, String>> = listOf(
        "dolby$SEP{0,3}vision" to "dolbyvision",
        "dolby$SEP{0,3}atmos" to "atmos",
        "dolby$SEP{0,3}digital$SEP{0,3}plus" to "ddplus",
        "hdr$SEP{0,3}10$SEP{0,3}(?:\\+|plus(?![\\p{L}\\p{Nd}]))" to "hdr10plus",
        "(?<![\\p{L}\\p{Nd}])dd$SEP{0,3}\\+" to "ddplus",
        "(?<![\\p{L}\\p{Nd}])e$SEP?ac$SEP?3(?!\\p{Nd})" to "eac3",
        "blu$SEP{0,3}ray" to "bluray",
        "web$SEP{0,3}dl(?!\\p{L})" to "webdl",
        "(?<![\\p{L}\\p{Nd}])h$SEP?264(?!\\p{Nd})" to "h264",
        "(?<![\\p{L}\\p{Nd}])h$SEP?265(?!\\p{Nd})" to "h265",
    ).map { (pattern, word) -> Regex(pattern) to word }

    /** One digit, a dot, one digit (7.1, 5.1, 2.0), never part of a longer number or a size ("9.8 GB"). */
    private const val CHANNEL_PATTERN =
        "(?<!\\p{Nd})(?<!\\p{Nd}\\.)\\p{Nd}\\.\\p{Nd}(?!\\p{Nd})(?![ \\t\\n\\r]*[kmgt]i?b(?![\\p{L}\\p{Nd}]))"
    private const val WORD_PATTERN = "[\\p{L}\\p{M}\\p{Nd}]+"
    private val CHANNEL = Regex(CHANNEL_PATTERN)
    private val WORD = Regex(WORD_PATTERN)
    private val TERM = Regex("$CHANNEL_PATTERN|$WORD_PATTERN")
    private val PART = Regex("\\p{Nd}+|[\\p{L}\\p{M}]+")
    private val NONSPACING_MARKS = Regex("\\p{Mn}+")
}
