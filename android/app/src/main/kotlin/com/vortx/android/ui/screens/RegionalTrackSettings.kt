package com.vortx.android.ui.screens

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import com.vortx.android.R
import com.vortx.android.model.RegionalTrackPreferences
import com.vortx.android.player.regionalLanguageChoices
import com.vortx.android.ui.theme.VortXTheme

@Composable
internal fun RegionalTrackSettings(
    value: RegionalTrackPreferences, linked: Boolean, onChange: (RegionalTrackPreferences) -> Unit,
) {
    SettingsSection(stringResource(R.string.track_region_title), stringResource(R.string.track_region_detail)) {
        if (!linked) TrackLanguageRow(stringResource(R.string.track_region_audio), value.audio) {
            onChange(value.copy(audio = it))
        }
        TrackLanguageRow(stringResource(R.string.track_region_caption), value.captions) {
            onChange(value.copy(captions = it))
        }
        ToggleRow(stringResource(R.string.track_region_anime), stringResource(R.string.track_region_anime_detail),
            value.anime) { onChange(value.copy(anime = it)) }
        if (value.anime) {
            TrackLanguageRow(stringResource(R.string.track_region_anime_audio), value.animeAudio) {
                onChange(value.copy(animeAudio = it))
            }
            TrackLanguageRow(stringResource(R.string.track_region_anime_caption), value.animeCaptions) {
                onChange(value.copy(animeCaptions = it))
            }
            ToggleRow(stringResource(R.string.track_region_anime_full), stringResource(R.string.track_region_anime_full_detail),
                value.animeFull) { onChange(value.copy(animeFull = it)) }
        }
    }
}

@Composable
private fun TrackLanguageRow(label: String, code: String, onSelect: (String) -> Unit) {
    val locale = LocalConfiguration.current.locales[0]
    val original = stringResource(R.string.track_region_original)
    val usual = stringResource(R.string.track_region_default)
    val choices = remember(locale, original, usual, code) {
        listOf("" to usual, RegionalTrackPreferences.ORIGINAL to original) + regionalLanguageChoices(locale, code)
    }
    val current = choices.indexOfFirst { it.first == code }.coerceAtLeast(0)
    var open by remember { mutableStateOf(false) }
    val colors = VortXTheme.colors
    Column(Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(role = Role.Button) { open = true }
        .padding(horizontal = VortXTheme.spacing.sm, vertical = VortXTheme.spacing.xs)) {
        Text(label, style = VortXTheme.type.body, color = colors.textPrimary)
        Text(choices[current].second, style = VortXTheme.type.label, color = colors.textSecondary)
    }
    if (!open) return
    val selectedFocus = remember { FocusRequester() }
    var initialFocus by remember { mutableStateOf(true) }
    val state = rememberLazyListState(initialFirstVisibleItemIndex = current)
    AlertDialog(
        onDismissRequest = { open = false },
        confirmButton = {
            TextButton(onClick = { open = false }) { Text(stringResource(R.string.track_region_close)) }
        },
        title = { Text(label, style = VortXTheme.type.cardTitle, color = colors.textPrimary) },
        containerColor = colors.surface3,
        text = {
            LazyColumn(state = state, modifier = Modifier.heightIn(max = 420.dp).selectableGroup()) {
                items(choices, key = { it.first }) { (id, name) ->
                    val selected = id == choices[current].first
                    Box(if (selected) Modifier.focusRequester(selectedFocus) else Modifier) {
                        OptionRow(name, null, selected) {
                            open = false
                            onSelect(id)
                        }
                    }
                    // The selected item can be far down the list. Request focus only once it exists.
                    if (selected && initialFocus) LaunchedEffect(id) {
                        selectedFocus.requestFocus()
                        initialFocus = false
                    }
                }
            }
        },
    )
}
