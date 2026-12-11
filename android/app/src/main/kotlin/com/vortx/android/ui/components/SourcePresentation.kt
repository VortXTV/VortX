package com.vortx.android.ui.components

/** Preserve add-on-authored text; parsed badges are supplementary, not a replacement formatter. */
internal fun sourceAuthoredText(title: String, description: String?): String =
    listOfNotNull(title, description).filter { it.isNotBlank() }.distinct().joinToString("\n")

/**
 * What a screen reader hears for one source row, on the phone and on Android TV: the add-on, the row's own
 * text, then the formats spelled out ([com.vortx.android.engine.StreamRanking.spokenRowFacts]), so a reader
 * says "Dolby Vision" and "18.4 gigabytes" instead of the pill text. Blank parts are left out.
 */
internal fun sourceRowSpokenLabel(addon: String, text: String, spokenFacts: String?): String =
    listOf("$addon source", text, spokenFacts.orEmpty()).filter { it.isNotBlank() }.joinToString(", ")
