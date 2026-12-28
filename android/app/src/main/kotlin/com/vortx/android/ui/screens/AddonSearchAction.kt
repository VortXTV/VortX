package com.vortx.android.ui.screens

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.engine.AddonSearchChoice
import com.vortx.android.engine.AddonSearchEdit
import com.vortx.android.model.InstalledAddon
import com.vortx.android.ui.tv.TvAddonActionButton
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.AddonsViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun AddonSearchAction(viewModel: AddonsViewModel, addon: InstalledAddon, tv: Boolean) {
    if (addon.isDisabled || !addon.hasCatalogs) return
    val management by viewModel.routeManagement.collectAsStateWithLifecycle()
    val snapshot = management ?: return
    val supported by produceState(AddonSearchChoice.none, addon) {
        value = withContext(Dispatchers.Default) { AddonSearchChoice.supported(addon) }
    }
    if (supported == AddonSearchChoice.none) return
    val scope = rememberCoroutineScope()
    var edit by remember(snapshot) { mutableStateOf<AddonSearchEdit?>(null) }
    var busy by remember(snapshot) { mutableStateOf(false) }
    var failed by remember(snapshot) { mutableStateOf(false) }
    val open: () -> Unit = {
        if (!busy) {
            busy = true
            scope.launch {
                edit = viewModel.editAddonSearch(snapshot, addon)
                failed = edit == null
                busy = false
            }
        }
    }
    val label = stringResource(R.string.addon_search_options)
    if (tv) TvAddonActionButton(label, open, Modifier.padding(top = 6.dp))
    else TextButton(onClick = open, enabled = !busy) { Text(label) }
    if (failed) {
        AlertDialog(onDismissRequest = { failed = false }, title = { Text(label) },
            text = { Text(stringResource(R.string.addon_search_error)) },
            confirmButton = {
                TextButton(onClick = { failed = false }) { Text(stringResource(R.string.addon_search_close)) }
            })
    }
    val original = edit ?: return
    AddonSearchOptionsDialog(tv, original.supported, original.choice, busy,
        cancel = { edit = null }, save = { choice ->
            if (!busy) {
                busy = true
                scope.launch {
                    failed = !viewModel.saveAddonSearch(original, choice)
                    edit = null
                    busy = false
                }
            }
        })
}

@Composable
internal fun AddonSearchOptionsDialog(tv: Boolean, supported: AddonSearchChoice, initial: AddonSearchChoice?,
    saving: Boolean, cancel: () -> Unit, save: (AddonSearchChoice) -> Unit) {
    var choice by remember(initial) { mutableStateOf(initial ?: AddonSearchChoice.none) }
    AlertDialog(
        onDismissRequest = { if (!saving) cancel() },
        title = { Text(stringResource(R.string.addon_search_options)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(stringResource(R.string.addon_search_explanation))
                if (initial == null) Text(stringResource(R.string.addon_search_damaged))
                if (supported.movies) SearchToggle(tv, stringResource(R.string.search_section_movies),
                    "search-movies", choice.movies, !saving) { choice = choice.copy(movies = it) }
                if (supported.series) SearchToggle(tv, stringResource(R.string.search_section_series),
                    "search-series", choice.series, !saving) { choice = choice.copy(series = it) }
            }
        },
        confirmButton = {
            TextButton(enabled = !saving, onClick = { save(choice) }, modifier = Modifier.testTag("search-save")) {
                Text(stringResource(R.string.addon_search_save))
            }
        },
        dismissButton = {
            TextButton(enabled = !saving, onClick = cancel) { Text(stringResource(R.string.addon_update_confirm_cancel)) }
        },
    )
}

@Composable
private fun SearchToggle(tv: Boolean, label: String, tag: String, checked: Boolean, enabled: Boolean, change: (Boolean) -> Unit) {
    val modifier = Modifier.fillMaxWidth().testTag(tag)
    if (tv) {
        val state = stringResource(if (checked) R.string.addon_search_on else R.string.addon_search_off)
        TvFilterChip(stringResource(R.string.addon_search_state, label, state), checked, { change(!checked) },
            modifier.padding(top = 10.dp), stateDescription = state, enabled = enabled, dialog = true)
    } else {
        Row(modifier.toggleable(checked, enabled, Role.Checkbox, onValueChange = change),
            verticalAlignment = Alignment.CenterVertically) {
            Checkbox(checked = checked, onCheckedChange = null, enabled = enabled, modifier = Modifier.padding(12.dp))
            Text(label)
        }
    }
}
