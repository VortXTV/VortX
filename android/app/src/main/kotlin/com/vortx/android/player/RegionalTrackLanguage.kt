package com.vortx.android.player

import com.vortx.android.singularity.LanguageIndexClient
import java.util.Locale

/** Keep the full language identity for playback. The source index intentionally groups by base language. */
internal data class RegionalTrackLanguage(val base: String, val script: String = "", val region: String = "") {
    val tag = listOf(base, script, region).filter(String::isNotEmpty).joinToString("-")
    private val likelyScript get() = script.ifEmpty {
        if (base != "zh") "" else when (region) {
            "tw", "hk", "mo" -> "hant"
            "cn", "sg" -> "hans"
            else -> ""
        }
    }

    /** Exact, compatible, neutral, then another variant. A bare preference retains file order. */
    fun rank(candidate: RegionalTrackLanguage?): Int {
        if (candidate == null || base != candidate.base) return NO_MATCH
        if (this == candidate || tag == base) return 0
        if (candidate.tag == base) return 3
        if (likelyScript.isNotEmpty() && candidate.likelyScript.isNotEmpty() &&
            likelyScript != candidate.likelyScript) return NO_MATCH
        if (region.isNotEmpty() && region == candidate.region || script.isNotEmpty() && script == candidate.script) return 1
        if (likelyScript.isNotEmpty() && likelyScript == candidate.likelyScript) return 2
        return 4
    }

    companion object {
        const val NO_MATCH = Int.MAX_VALUE
        private val tagPattern = Regex("([a-z]{2,3})(?:-([a-z]{4}))?(?:-([a-z]{2}|[0-9]{3}))?")
        private val namedTag = Regex("""(.+) (?:\[([a-z0-9_-]+)]|\(([a-z0-9_-]+)\))""")
        private val roleSuffix = Regex("""\s*(?:\[|\()?\b(?:sdh|cc|forced|original|hearing impaired)\b(?:\]|\))?$""")
        private val aliases = mapOf(
            "brazilian portuguese" to "pt-br", "portuguese (brazil)" to "pt-br", "português (brasil)" to "pt-br",
            "european portuguese" to "pt-pt", "portuguese (portugal)" to "pt-pt", "português (portugal)" to "pt-pt",
            "latin american spanish" to "es-419", "spanish (latin america)" to "es-419", "español (latinoamérica)" to "es-419",
            "spanish (mexico)" to "es-mx", "spanish (spain)" to "es-es", "castilian spanish" to "es-es",
            "english (uk)" to "en-gb", "english (united kingdom)" to "en-gb", "british english" to "en-gb",
            "english (us)" to "en-us", "english (united states)" to "en-us", "american english" to "en-us",
            "french (canada)" to "fr-ca", "canadian french" to "fr-ca", "french (france)" to "fr-fr",
            "chinese (traditional)" to "zh-hant", "traditional chinese" to "zh-hant", "繁體中文" to "zh-hant",
            "chinese (simplified)" to "zh-hans", "simplified chinese" to "zh-hans", "简体中文" to "zh-hans",
            "serbian (latin)" to "sr-latn", "serbian (cyrillic)" to "sr-cyrl",
        )

        fun parse(raw: String?): RegionalTrackLanguage? {
            if (raw == null || raw.length !in 2..32) return null
            val tag = raw.trim().replace('_', '-').lowercase(Locale.ROOT)
            if (tag.substringBefore('-') in unknown || tag.substringBefore('-').length !in 2..3) return null
            // Validate variants and extensions, retaining only the playback language, script and region.
            val parts = tagPattern.matchEntire(tag) ?: run {
                if ('-' !in tag) return null
                val locale = try { Locale.Builder().setLanguageTag(tag).build() }
                    catch (_: java.util.IllformedLocaleException) { return null }
                val identity = listOf(locale.language, locale.script, locale.country)
                    .filter(String::isNotEmpty).joinToString("-").lowercase(Locale.ROOT)
                tagPattern.matchEntire(identity) ?: return null
            }
            val (language, script, region) = parts.destructured
            val base = LanguageIndexClient.foldLanguage(language)?.takeUnless { it == "un" } ?: return null
            if (language == "pob") {
                if (region.isNotEmpty() && region != "br") return null
                return RegionalTrackLanguage("pt", script, "br")
            }
            return RegionalTrackLanguage(base, script, region)
        }

        /** Allow complete regional labels, never a filename fragment or a contradiction of supplied metadata. */
        fun read(raw: String?, title: String?): RegionalTrackLanguage? {
            val tag = parse(raw)
            if (title == null || title.length !in 2..128 || tag != null && tag.script.isNotEmpty() && tag.region.isNotEmpty())
                return tag
            val label = title.trim().lowercase(Locale.ROOT).replace(roleSuffix, "").trim()
            val named = namedTag.matchEntire(label)?.let { match ->
                val (name, square, round) = match.destructured
                val code = parse(square.ifEmpty { round }) ?: return@let null
                val locale = Locale.forLanguageTag(code.base)
                code.takeIf { name.equals(locale.getDisplayLanguage(Locale.ENGLISH), true) ||
                    name.equals(locale.getDisplayLanguage(locale), true) }
            }
            val explicit = (named ?: parse(aliases[label] ?: label))?.takeIf { it.tag != it.base } ?: return tag
            if (tag == null) return explicit.takeIf { raw.isNullOrBlank() || raw.lowercase(Locale.ROOT) in unknown }
            if (tag.base != explicit.base || tag.script.isNotEmpty() && explicit.script.isNotEmpty() && tag.script != explicit.script ||
                tag.region.isNotEmpty() && explicit.region.isNotEmpty() && tag.region != explicit.region ||
                tag.likelyScript.isNotEmpty() && explicit.likelyScript.isNotEmpty() && tag.likelyScript != explicit.likelyScript)
                return tag
            return RegionalTrackLanguage(tag.base, tag.script.ifEmpty { explicit.script }, tag.region.ifEmpty { explicit.region })
        }

        private val unknown = setOf("und", "unknown", "unk")
    }
}

internal fun PlayerTrack.regionalLanguage() = RegionalTrackLanguage.read(lang, title)

private val originalLabel = Regex("""original(?: audio| language| version)?""", RegexOption.IGNORE_CASE)
private val originalSuffix = Regex("""(.+) (?:\[original]|\(original\))""", RegexOption.IGNORE_CASE)

internal val PlayerTrack.markedOriginal: Boolean
    get() {
        if (disposition.commentary) return false
        disposition.original?.let { return it }
        if (title.length !in 1..128) return false
        val label = title.trim()
        if (originalLabel.matches(label)) return true
        val name = originalSuffix.matchEntire(label)?.groupValues?.get(1) ?: return false
        val tag = regionalLanguage() ?: return false
        val locale = Locale.forLanguageTag(tag.tag)
        return name.equals(locale.getDisplayLanguage(Locale.ENGLISH), true) ||
            name.equals(locale.getDisplayLanguage(locale), true) ||
            RegionalTrackLanguage.read(null, name) == tag
    }

internal fun List<RegionalTrackLanguage>.priority(candidate: RegionalTrackLanguage?): Int {
    if (candidate == null) return RegionalTrackLanguage.NO_MATCH
    // A generic inherited fallback cannot re-enable a script that this viewer explicitly ruled out.
    var conflictingScript = false
    for ((index, desired) in withIndex()) {
        if (desired.base != candidate.base || conflictingScript && desired.tag == desired.base) continue
        val rank = desired.rank(candidate)
        if (rank != RegionalTrackLanguage.NO_MATCH) return index * 5 + rank
        conflictingScript = true
    }
    return RegionalTrackLanguage.NO_MATCH
}

/** Retain every equally good audio mix for the role and output-layout refinements. */
internal fun List<PlayerTrack>.bestLanguage(languages: List<String>): List<PlayerTrack> {
    val desired = languages.mapNotNull(RegionalTrackLanguage::parse)
    var best = RegionalTrackLanguage.NO_MATCH
    val results = mutableListOf<PlayerTrack>()
    for (track in this) {
        val priority = desired.priority(track.regionalLanguage())
        if (priority == RegionalTrackLanguage.NO_MATCH || priority > best) continue
        if (priority < best) results.clear()
        best = priority
        results.add(track)
    }
    return results
}

private val sdhMarker = Regex("""(?:^|[^\p{L}\p{N}])(?:sdh|cc|hearing[ -]impaired|closed captions?)(?:$|[^\p{L}\p{N}])""",
    RegexOption.IGNORE_CASE)

private val negativeSdh = Regex("""\b(?:(?:non|not|no)[ ._-]+(?:sdh|cc|hearing[ -]impaired|closed captions?)|(?:sdh|cc)[ ._-]+off)\b""",
    RegexOption.IGNORE_CASE)

internal fun isSdhLabel(label: String?): Boolean =
    label != null && label.length <= 512 && sdhMarker.containsMatchIn(label) && !negativeSdh.containsMatchIn(label)

internal val PlayerTrack.accessibleCaption: Boolean get() = disposition.sdh || isSdhLabel(title)

private val commonVariants = listOf(
    "en-us", "en-gb", "en-au", "en-ca", "en-in", "es-es", "es-419", "es-mx", "fr-ca", "fr-fr", "pt-br", "pt-pt",
    "zh-hans", "zh-hant", "zh-cn", "zh-tw", "zh-hk", "sr-cyrl", "sr-latn", "de-de", "de-at", "de-ch",
)

internal fun regionalLanguageChoices(locale: Locale, current: String): List<Pair<String, String>> {
    val tags = com.vortx.android.model.TrackPreferences.commonLanguages.map { it.first } + commonVariants +
        listOfNotNull(RegionalTrackLanguage.parse(current)?.tag)
    return tags.distinct().map { code ->
        val language = Locale.forLanguageTag(code)
        code to language.getDisplayName(locale).ifBlank { language.toLanguageTag() }
    }.sortedBy { it.second.lowercase(locale) }
}
