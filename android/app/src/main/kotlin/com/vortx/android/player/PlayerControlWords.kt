package com.vortx.android.player

import android.content.res.Resources
import androidx.annotation.PluralsRes
import androidx.annotation.StringRes
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import com.vortx.android.R
import com.vortx.android.skip.SkipSegment

@Composable
internal fun playerCount(@PluralsRes id: Int, count: Int): String = pluralStringResource(id, count, count)

internal data class PlayerSkipWords(
    @StringRes val manual: Int,
    @StringRes val timer: Int,
    @PluralsRes val spoken: Int,
    @StringRes val cancel: Int,
)

internal fun playerSkipWords(kind: SkipSegment.Kind): PlayerSkipWords = when (kind) {
    SkipSegment.Kind.INTRO -> PlayerSkipWords(R.string.player_skip_intro, R.string.player_skip_intro_timer,
        R.plurals.player_skip_intro_spoken, R.string.player_skip_intro_cancel)
    SkipSegment.Kind.RECAP -> PlayerSkipWords(R.string.player_skip_recap, R.string.player_skip_recap_timer,
        R.plurals.player_skip_recap_spoken, R.string.player_skip_recap_cancel)
    SkipSegment.Kind.CREDITS -> PlayerSkipWords(R.string.player_skip_credits, R.string.player_skip_credits_timer,
        R.plurals.player_skip_credits_spoken, R.string.player_skip_credits_cancel)
    SkipSegment.Kind.PREVIEW -> PlayerSkipWords(R.string.player_skip_preview, R.string.player_skip_preview_timer,
        R.plurals.player_skip_preview_spoken, R.string.player_skip_preview_cancel)
}

@Composable
internal fun playerTimeWords(): PlayerTimeLabel.Words {
    val resources = LocalContext.current.resources
    return remember(resources, LocalConfiguration.current) { playerTimeWords(resources) }
}

// Only app-owned template keys enter this mapping. Formatted values are never interpreted as keys.
internal fun playerTimeWords(resources: Resources) = PlayerTimeLabel.Words(
    decimalSeparator = java.text.DecimalFormatSymbols.getInstance(resources.configuration.locales[0]).decimalSeparator,
    template = { key ->
        resources.getString(when (key) {
            "TOTAL_A11Y" -> R.string.player_time_total_a11y
            "REMAINING_A11Y" -> R.string.player_time_remaining_a11y
            "ENDS" -> R.string.player_time_ends
            "ENDS_A11Y" -> R.string.player_time_ends_a11y
            "CREDITS" -> R.string.player_time_credits
            "CREDITS_A11Y" -> R.string.player_time_credits_a11y
            "CLOCK_A11Y" -> R.string.player_time_clock_a11y
            "HOLD_PILL" -> R.string.player_time_hold_pill
            "HOLD_PILL_A11Y" -> R.string.player_time_hold_pill_a11y
            else -> error("Unknown player time template")
        })
    },
    unit = { count, word ->
        val id = when (word) {
            "hour" -> R.plurals.player_time_duration_hour
            "minute" -> R.plurals.player_time_duration_minute
            "second" -> R.plurals.player_time_duration_second
            else -> error("Unknown player time unit")
        }
        resources.getQuantityString(id, count.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(), count)
    },
)
