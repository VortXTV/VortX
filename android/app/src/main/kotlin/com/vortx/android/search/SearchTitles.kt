package com.vortx.android.search

import java.text.Normalizer
import java.util.Locale

/// Ceiling on how many as-you-type suggestions the search field offers at once, matching Apple's
/// `CoreBridge.searchSuggestionTitles` cap so the two form factors surface the same short list.
internal const val MAX_SEARCH_SUGGESTIONS = 10

private val COMBINING_MARKS = Regex("\\p{Mn}+")

/// Fold diacritics and lowercase so "amelie" matches "Amelie" and "Amelie". Mirrors Apple's
/// diacritic-insensitive comparison for search completion (folding + case-insensitive contains).
internal fun normalizeForSuggestion(value: String): String =
    Normalizer.normalize(value.trim(), Normalizer.Form.NFD)
        .replace(COMBINING_MARKS, "")
        .lowercase(Locale.ROOT)
