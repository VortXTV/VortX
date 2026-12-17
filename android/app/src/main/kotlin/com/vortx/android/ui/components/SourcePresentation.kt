package com.vortx.android.ui.components

/** Preserve add-on-authored text; parsed badges are supplementary, not a replacement formatter. */
internal fun sourceAuthoredText(title: String, description: String?): String =
    listOfNotNull(title, description).filter { it.isNotBlank() }.distinct().joinToString("\n")

// Preserve the visible provider text. Only the independently checked fact should be spoken.
private val authoredSwarm = Regex(
    """(?:👤️?[:\t\p{Zs}]*|\bseed(?:er)?s?[\t\p{Zs}]*:[\t\p{Zs}]*|\b(?:seeds|seeders)[\t\p{Zs}]+(?=\d+[\t\p{Zs}]*[|,/]?[\t\p{Zs}]*(?:peers?|leech(?:ers|es)?)(?![a-z])))[+-]?\d[\d,.\u202f]*(?:e[+-]?\d+|k)?|\b\d[\d,.\u202f]*(?:e[+-]?\d+|k)?[\t\p{Zs}]+(?:seeds|seeders?)\b""",
    RegexOption.IGNORE_CASE,
)

/**
 * What a screen reader hears for one source row, on the phone and on Android TV: the add-on, the row's own
 * text, then the formats spelled out ([com.vortx.android.engine.StreamRanking.spokenRowFacts]), so a reader
 * says "Dolby Vision" and "18.4 gigabytes" instead of the pill text. Blank parts are left out.
 */
internal fun sourceRowSpokenLabel(addon: String, text: String, spokenFacts: String?): String =
    listOf("$addon source", authoredSwarm.replace(text, " ").trim(), spokenFacts.orEmpty()).filter { it.isNotBlank() }.joinToString(", ")
