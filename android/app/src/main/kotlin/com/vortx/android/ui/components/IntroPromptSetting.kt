package com.vortx.android.ui.components

import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.skip.IntroPromptTiming
import com.vortx.android.ui.theme.VortXShapes
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip

@Composable
internal fun IntroPromptSetting(store: TrackPreferencesStore, automaticIntro: Boolean, tv: Boolean) {
    if (!store.canEditPriorities) return
    var seconds by remember(store) { mutableIntStateOf(store.introPromptSeconds) }
    fun update(value: Int) {
        store.introPromptSeconds = value
        seconds = store.introPromptSeconds
    }

    val offset = when {
        seconds < 0 -> stringResource(R.string.intro_prompt_early, -seconds)
        seconds > 0 -> stringResource(R.string.intro_prompt_late, seconds)
        else -> stringResource(R.string.intro_prompt_default)
    }
    val colors = VortXTheme.colors
    val type = VortXTheme.type
    val spacing = VortXTheme.spacing
    Column(
        Modifier.padding(horizontal = if (tv) spacing.xs else spacing.sm, vertical = spacing.sm),
        verticalArrangement = Arrangement.spacedBy(spacing.xs),
    ) {
        Text(stringResource(R.string.intro_prompt_title), style = type.cardTitle, color = colors.textPrimary)
        Text(offset, Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            style = type.body, color = colors.textPrimary)
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(spacing.xs),
            verticalArrangement = Arrangement.spacedBy(spacing.xs),
        ) {
            PromptAction(tv, stringResource(R.string.intro_prompt_earlier), offset,
                seconds > -IntroPromptTiming.LIMIT) { update(seconds - 1) }
            PromptAction(tv, stringResource(R.string.intro_prompt_later), offset,
                seconds < IntroPromptTiming.LIMIT) { update(seconds + 1) }
            PromptAction(tv, stringResource(R.string.intro_prompt_reset), offset, true) { update(0) }
        }
        val preview = IntroPromptTiming.previewSecond(seconds)
        Text(stringResource(R.string.intro_prompt_example, preview), style = type.label, color = colors.textSecondary)
        if (automaticIntro && seconds > 0) {
            Text(stringResource(R.string.intro_prompt_countdown), style = type.label, color = colors.textSecondary)
        }
        Text(stringResource(R.string.intro_prompt_local), style = type.label, color = colors.textSecondary)
    }
}

@Composable
private fun PromptAction(tv: Boolean, label: String, description: String, enabled: Boolean, change: () -> Unit) {
    val size = Modifier.heightIn(min = 48.dp)
    if (tv) {
        TvFilterChip(label, false, change, size, stateDescription = description, enabled = enabled)
    } else {
        var focused by remember { mutableStateOf(false) }
        val modifier = size.onFocusChanged { focused = it.isFocused }
            .then(if (focused) Modifier.border(2.dp, VortXTheme.colors.accentBright, VortXShapes.pill) else Modifier)
        Chip(label, false, change, modifier, enabled = enabled, stateDescription = description)
    }
}
