package com.vortx.android.ui.theme

import androidx.annotation.StringRes
import com.vortx.android.R

/**
 * The string resources for theme file refusals and notes (res/values/strings_theme_file.xml), ready for the import
 * screen that comes with applying themes. A note that names a setting takes the setting's label as its one argument:
 * `stringResource(note(code), stringResource(field(name)))`. Word for word the same as Apple (ThemeFileCopy.swift) and
 * the web (themeFile.ts); ThemeFileCopyTest holds all three to the shared fixture.
 */
object ThemeFileCopy {
    @StringRes
    fun refusal(refusal: ThemeFileRefusal): Int = when (refusal) {
        ThemeFileRefusal.TooLarge -> R.string.theme_file_refusal_too_large
        ThemeFileRefusal.Unreadable -> R.string.theme_file_refusal_unreadable
        ThemeFileRefusal.NewerVersion -> R.string.theme_file_refusal_newer_version
        ThemeFileRefusal.NoAccent -> R.string.theme_file_refusal_no_accent
    }

    /** The words for a note's code, or null for a code this version doesn't know. */
    @StringRes
    fun note(code: String): Int? = when (code) {
        "nameMissing" -> R.string.theme_file_note_name_missing
        "nameShortened" -> R.string.theme_file_note_name_shortened
        "authorShortened" -> R.string.theme_file_note_author_shortened
        "invalidValue" -> R.string.theme_file_note_invalid_value
        "oledCanvas" -> R.string.theme_file_note_oled_canvas
        "contrastDarkened" -> R.string.theme_file_note_contrast_darkened
        "contrastLightened" -> R.string.theme_file_note_contrast_lightened
        "rangeAdjusted" -> R.string.theme_file_note_range_adjusted
        "fixedColors" -> R.string.theme_file_note_fixed_colors
        "notUsed" -> R.string.theme_file_note_not_used
        "webCssTooLarge" -> R.string.theme_file_note_web_css_too_large
        "webCssImport" -> R.string.theme_file_note_web_css_import
        "webCssLinks" -> R.string.theme_file_note_web_css_links
        "webCssRules" -> R.string.theme_file_note_web_css_rules
        "webCssFunctions" -> R.string.theme_file_note_web_css_functions
        "webCssEscapes" -> R.string.theme_file_note_web_css_escapes
        "webCssCharacters" -> R.string.theme_file_note_web_css_characters
        else -> null
    }

    /** How a viewer would name a setting inside a note, or null for a field this version doesn't know. */
    @StringRes
    fun field(field: String): Int? = when (field) {
        "author" -> R.string.theme_file_field_author
        "chrome" -> R.string.theme_file_field_chrome
        "depth" -> R.string.theme_file_field_depth
        "textScale" -> R.string.theme_file_field_text_scale
        "cornerScale" -> R.string.theme_file_field_corner_scale
        "webCss" -> R.string.theme_file_field_web_css
        "accent" -> R.string.theme_file_field_accent
        "accentBright" -> R.string.theme_file_field_accent_bright
        "canvas" -> R.string.theme_file_field_canvas
        "surface1" -> R.string.theme_file_field_surface_1
        "surface2" -> R.string.theme_file_field_surface_2
        "surface3" -> R.string.theme_file_field_surface_3
        "hairline" -> R.string.theme_file_field_hairline
        "focusRing" -> R.string.theme_file_field_focus_ring
        "playerAccent" -> R.string.theme_file_field_player_accent
        else -> null
    }
}
