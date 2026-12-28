package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.prefs.AmbientEffects
import com.vortx.android.ui.prefs.VisualEffects
import com.vortx.android.ui.prefs.currentVisualEffects
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.theme.viewerFocusRing
import com.vortx.android.ui.tv.TvFilterChip

@Composable
internal fun <T> BrowseChoice(tv: Boolean, label: String, selected: T, options: List<Pair<T, String>>, choose: (T) -> Unit) {
    Column(Modifier.padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs),
        verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
        Text(label, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
        FlowRow(horizontalArrangement = Arrangement.spacedBy(VortXTheme.spacing.sm),
            verticalArrangement = Arrangement.spacedBy(VortXTheme.spacing.xs)) {
            options.forEach { (value, name) ->
                if (tv) TvFilterChip(name, selected == value, { choose(value) })
                else Chip(name, selected == value, { choose(value) },
                    modifier = Modifier.heightIn(min = 48.dp).viewerFocusRing())
            }
        }
    }
}

@Composable
internal fun BrowsingEffectsSettings(tv: Boolean) {
    val context = LocalContext.current
    val prefs = remember(context) { VisualEffects.browsingPrefs(context) }
    var choice by remember(prefs) { mutableStateOf(VisualEffects.ambient(prefs)) }
    val light = currentVisualEffects().lightweight
    val detail = stringResource(R.string.browse_ambient_detail)
    val controls: @Composable () -> Unit = {
        val label = stringResource(R.string.browse_lightweight)
        val explanation = stringResource(R.string.browse_lightweight_detail)
        val setLight: (Boolean) -> Unit = { prefs.edit().putBoolean(VisualEffects.KEY_LIGHTWEIGHT, it).apply() }
        if (tv) {
            TvFilterChip(label, light, { setLight(!light) })
            Text(explanation, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
        } else ToggleRow(label, explanation, light, setLight)
        BrowseChoice(tv, stringResource(R.string.browse_ambient), choice, listOf(
            AmbientEffects.SYSTEM to stringResource(R.string.browse_ambient_system),
            AmbientEffects.ALWAYS to stringResource(R.string.browse_ambient_always),
            AmbientEffects.OFF to stringResource(R.string.browse_ambient_off),
        )) {
            choice = it
            prefs.edit().putString(VisualEffects.KEY_AMBIENT, it.name).apply()
        }
    }
    if (tv) {
        controls()
        Text(detail, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
    } else SettingsSection(stringResource(R.string.browse_effects), detail, controls)
}
